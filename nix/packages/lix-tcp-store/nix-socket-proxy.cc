#include <arpa/inet.h>
#include <cerrno>
#include <csignal>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fcntl.h>
#include <fstream>
#include <netinet/in.h>
#include <poll.h>
#include <string>
#include <sys/socket.h>
#include <sys/time.h>
#include <sys/un.h>
#include <unistd.h>

namespace {

bool constant_time_eq(const std::string & a, const std::string & b)
{
    if (a.size() != b.size()) {
        return false;
    }
    volatile unsigned char diff = 0;
    for (size_t i = 0; i < a.size(); ++i) {
        diff |= static_cast<unsigned char>(a[i]) ^ static_cast<unsigned char>(b[i]);
    }
    return diff == 0;
}

bool read_exact_with_timeout(int fd, std::string & out, size_t len)
{
    out.resize(len);
    size_t got = 0;
    while (got < len) {
        ssize_t n = ::recv(fd, out.data() + got, len - got, 0);
        if (n < 0) {
            if (errno == EINTR) {
                continue;
            }
            return false;
        }
        if (n == 0) {
            return false;
        }
        got += static_cast<size_t>(n);
    }
    return true;
}

bool write_all(int fd, const char * buf, size_t len)
{
    size_t sent = 0;
    while (sent < len) {
        ssize_t n = ::send(fd, buf + sent, len - sent, 0);
        if (n < 0) {
            if (errno == EINTR) {
                continue;
            }
            return false;
        }
        sent += static_cast<size_t>(n);
    }
    return true;
}

int connect_unix(const std::string & path)
{
    int fd = ::socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) {
        return -1;
    }

    struct sockaddr_un addr{};
    addr.sun_family = AF_UNIX;
    if (path.size() >= sizeof(addr.sun_path)) {
        ::close(fd);
        errno = ENAMETOOLONG;
        return -1;
    }
    std::memcpy(addr.sun_path, path.c_str(), path.size() + 1);

    if (::connect(fd, reinterpret_cast<struct sockaddr *>(&addr), sizeof(addr)) < 0) {
        int saved = errno;
        ::close(fd);
        errno = saved;
        return -1;
    }
    return fd;
}

void splice_loop(int client_fd, int daemon_fd)
{
    char buf[65536];
    bool client_open = true;
    bool daemon_open = true;

    while (client_open || daemon_open) {
        struct pollfd fds[2]{};
        fds[0].fd = client_open ? client_fd : -1;
        fds[0].events = POLLIN;
        fds[1].fd = daemon_open ? daemon_fd : -1;
        fds[1].events = POLLIN;

        int rc = ::poll(fds, 2, -1);
        if (rc < 0) {
            if (errno == EINTR) {
                continue;
            }
            break;
        }

        if (client_open && (fds[0].revents & (POLLIN | POLLHUP | POLLERR))) {
            ssize_t n = ::recv(client_fd, buf, sizeof(buf), 0);
            if (n < 0 && errno == EINTR) {
                continue;
            }
            if (n <= 0) {
                client_open = false;
                ::shutdown(daemon_fd, SHUT_WR);
            } else if (!write_all(daemon_fd, buf, static_cast<size_t>(n))) {
                break;
            }
        }

        if (daemon_open && (fds[1].revents & (POLLIN | POLLHUP | POLLERR))) {
            ssize_t n = ::recv(daemon_fd, buf, sizeof(buf), 0);
            if (n < 0 && errno == EINTR) {
                continue;
            }
            if (n <= 0) {
                daemon_open = false;
                ::shutdown(client_fd, SHUT_WR);
            } else if (!write_all(client_fd, buf, static_cast<size_t>(n))) {
                break;
            }
        }
    }
}

void handle_client(int client_fd, const std::string & expected_token, const std::string & unix_path)
{
    struct timeval tv{};
    tv.tv_sec = 2;
    tv.tv_usec = 0;
    ::setsockopt(client_fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));

    std::string line;
    if (!read_exact_with_timeout(client_fd, line, expected_token.size() + 1)) {
        return;
    }
    if (line.back() != '\n') {
        return;
    }
    line.pop_back();
    if (!constant_time_eq(line, expected_token)) {
        return;
    }

    tv.tv_sec = 0;
    tv.tv_usec = 0;
    ::setsockopt(client_fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));

    int daemon_fd = connect_unix(unix_path);
    if (daemon_fd < 0) {
        std::perror("connect_unix");
        return;
    }

    splice_loop(client_fd, daemon_fd);
    ::close(daemon_fd);
}

} // namespace

int main(int argc, char ** argv)
{
    if (argc != 4) {
        std::fprintf(stderr, "usage: %s <port> <unix-socket> <token-file>\n", argv[0]);
        return 2;
    }

    int port = std::atoi(argv[1]);
    std::string unix_path = argv[2];
    std::string token_file = argv[3];

    std::ifstream tf(token_file);
    std::string token;
    if (!std::getline(tf, token) || token.empty()) {
        std::fprintf(stderr, "failed to read token from %s\n", token_file.c_str());
        return 1;
    }

    std::signal(SIGPIPE, SIG_IGN);
    std::signal(SIGCHLD, SIG_IGN);

    int listen_fd = ::socket(AF_INET, SOCK_STREAM, 0);
    if (listen_fd < 0) {
        std::perror("socket");
        return 1;
    }

    int yes = 1;
    ::setsockopt(listen_fd, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));

    struct sockaddr_in addr{};
    addr.sin_family = AF_INET;
    addr.sin_port = htons(static_cast<uint16_t>(port));
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);

    if (::bind(listen_fd, reinterpret_cast<struct sockaddr *>(&addr), sizeof(addr)) < 0) {
        std::perror("bind");
        return 1;
    }
    if (::listen(listen_fd, 64) < 0) {
        std::perror("listen");
        return 1;
    }

    while (true) {
        int client_fd = ::accept(listen_fd, nullptr, nullptr);
        if (client_fd < 0) {
            if (errno == EINTR) {
                continue;
            }
            std::perror("accept");
            return 1;
        }

        pid_t pid = ::fork();
        if (pid == 0) {
            ::close(listen_fd);
            handle_client(client_fd, token, unix_path);
            ::close(client_fd);
            _exit(0);
        }
        ::close(client_fd);
    }
}
