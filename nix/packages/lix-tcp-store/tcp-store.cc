#include "lix/libstore/indirect-root-store.hh"
#include "lix/libstore/remote-store-connection.hh"
#include "lix/libstore/remote-store.hh"
#include "lix/libstore/store-api.hh"
#include "lix/libstore/worker-protocol.hh"
#include "lix/libutil/abstract-setting-to-json.hh"
#include "lix/libutil/config-impl.hh"
#include "lix/libutil/error.hh"
#include "lix/libutil/file-descriptor.hh"
#include "lix/libutil/result.hh"

#include <cerrno>
#include <chrono>
#include <cstdlib>
#include <netdb.h>
#include <sys/socket.h>
#include <sys/types.h>
#include <utility>

namespace nix {

struct TcpRemoteStoreConfig : virtual LocalFSStoreConfig, virtual RemoteStoreConfig
{
    TcpRemoteStoreConfig(const Params & params)
        : StoreConfig(params)
        , LocalFSStoreConfig(params)
        , RemoteStoreConfig(params)
    {
    }

    const std::string name() override { return "TCP Daemon Store"; }

    std::string doc() override
    {
        return "Connects to a Nix daemon over TCP (for sandboxed environments without AF_UNIX).";
    }
};

class TcpRemoteStore
    : public virtual IndirectRootStore
    , public virtual RemoteStore
{
    TcpRemoteStoreConfig config_;
    std::string host_;
    std::string port_;

    static std::pair<std::string, std::string> parseHostPort(std::string uri)
    {
        while (!uri.empty() && uri.back() == '/') {
            uri.pop_back();
        }
        if (uri.empty()) {
            throw UsageError("tcp:// store URI must specify host:port");
        }

        if (uri.front() == '[') {
            auto close = uri.find(']');
            if (close == std::string::npos || close + 1 >= uri.size() || uri[close + 1] != ':') {
                throw UsageError("invalid IPv6 tcp:// store URI '%s' (expected [host]:port)", uri);
            }
            auto host = uri.substr(1, close - 1);
            auto port = uri.substr(close + 2);
            if (host.empty() || port.empty()) {
                throw UsageError("invalid IPv6 tcp:// store URI '%s'", uri);
            }
            return {host, port};
        }

        auto colon = uri.rfind(':');
        if (colon == std::string::npos) {
            throw UsageError("tcp:// store URI '%s' must include a port (e.g. tcp://127.0.0.1:3939)", uri);
        }
        auto host = uri.substr(0, colon);
        auto port = uri.substr(colon + 1);
        if (host.empty() || port.empty()) {
            throw UsageError("invalid tcp:// store URI '%s'", uri);
        }
        return {host, port};
    }

public:
    TcpRemoteStore(const std::string & /* scheme */, std::string uri, TcpRemoteStoreConfig config)
        : Store(config)
        , RemoteStore(config)
        , config_(std::move(config))
    {
        std::tie(host_, port_) = parseHostPort(std::move(uri));
    }

    TcpRemoteStoreConfig & config() override { return config_; }
    const TcpRemoteStoreConfig & config() const override { return config_; }

    std::string getUri() override
    {
        if (host_.find(':') != std::string::npos) {
            return "tcp://[" + host_ + "]:" + port_;
        }
        return "tcp://" + host_ + ":" + port_;
    }

    static std::set<std::string> uriSchemes()
    {
        return {"tcp"};
    }

    ref<FSAccessor> getFSAccessor() override
    {
        return LocalFSStore::getFSAccessor();
    }

    kj::Promise<Result<box_ptr<AsyncInputStream>>>
    narFromPath(const StorePath & path, const Activity * context) override
    {
        return LocalFSStore::narFromPath(path, context);
    }

    kj::Promise<Result<void>> repairPath(const StorePath & /* path */) override
    try {
        unsupported(
            "repairPath",
            HintFmt("This command must be run as %s with %s", "root", "--store local").str()
        );
    } catch (...) {
        return {result::current_exception()};
    }

    kj::Promise<Result<void>> addIndirectRoot(const Path & path) override
    try {
        auto conn = LIX_TRY_AWAIT(getConnection());
        LIX_TRY_AWAIT(conn.sendCommand(WorkerProto::Op::AddIndirectRoot, path));
        co_return result::success();
    } catch (...) {
        co_return result::current_exception();
    }

private:
    struct Connection : RemoteStore::Connection
    {
        AutoCloseFD fd;

        int getFD() const override
        {
            return fd.get();
        }
    };

    ref<RemoteStore::Connection> openConnection() override
    {
        struct addrinfo hints{};
        hints.ai_family = AF_UNSPEC;
        hints.ai_socktype = SOCK_STREAM;

        struct addrinfo * res = nullptr;
        int rc = getaddrinfo(host_.c_str(), port_.c_str(), &hints, &res);
        if (rc != 0) {
            throw Error("resolving %s:%s: %s", host_, port_, gai_strerror(rc));
        }
        auto freeRes = kj::defer([&] { freeaddrinfo(res); });

        AutoCloseFD fd;
        int lastErrno = 0;
        for (auto * p = res; p != nullptr; p = p->ai_next) {
            AutoCloseFD candidate{::socket(p->ai_family, p->ai_socktype, p->ai_protocol)};
            if (!candidate) {
                lastErrno = errno;
                continue;
            }
            if (::connect(candidate.get(), p->ai_addr, p->ai_addrlen) == 0) {
                fd = std::move(candidate);
                break;
            }
            lastErrno = errno;
        }

        if (!fd) {
            throw SysError(lastErrno, "connecting to nix daemon at %s:%s", host_, port_);
        }

        if (const char * token = std::getenv("NIX_TCP_TOKEN"); token && *token) {
            std::string line = std::string(token) + "\n";
            size_t sent = 0;
            while (sent < line.size()) {
                ssize_t n = ::send(fd.get(), line.data() + sent, line.size() - sent, 0);
                if (n < 0) {
                    if (errno == EINTR) {
                        continue;
                    }
                    throw SysError("sending auth token to nix-socket-proxy at %s:%s", host_, port_);
                }
                sent += static_cast<size_t>(n);
            }
        }

        auto conn = make_ref<Connection>();
        conn->fd = std::move(fd);
        conn->startTime = std::chrono::steady_clock::now();
        return conn;
    }
};

} // namespace nix

extern "C" void nix_plugin_entry()
{
    nix::StoreImplementations::add<nix::TcpRemoteStore, nix::TcpRemoteStoreConfig>();
}
