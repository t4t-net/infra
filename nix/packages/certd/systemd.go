package main

import (
	"context"
	"fmt"
	"net"
	"os"
	"os/exec"
	"strings"
)

type Notifier interface {
	Notify(state string) error
}

type SDNotifier struct{}

func (SDNotifier) Notify(state string) error {
	sock := os.Getenv("NOTIFY_SOCKET")
	if sock == "" {
		return nil
	}
	conn, err := net.DialUnix("unixgram", nil, &net.UnixAddr{Name: sock, Net: "unixgram"})
	if err != nil {
		return fmt.Errorf("dial NOTIFY_SOCKET %q: %w", sock, err)
	}
	defer conn.Close()
	if _, err := conn.Write([]byte(state)); err != nil {
		return fmt.Errorf("write sd_notify %q: %w", state, err)
	}
	return nil
}

type UnitReloader interface {
	Reload(ctx context.Context, unit string) error
	Start(ctx context.Context, unit string) error
}

type SystemctlReloader struct {
	Bin string
}

func (r SystemctlReloader) bin() string {
	if r.Bin == "" {
		return "systemctl"
	}
	return r.Bin
}

func (r SystemctlReloader) Reload(ctx context.Context, unit string) error {
	cmd := exec.CommandContext(ctx, r.bin(), "try-reload-or-restart", unit)
	out, err := cmd.CombinedOutput()
	if err != nil {
		return fmt.Errorf("systemctl try-reload-or-restart %s: %w (%s)", unit, err, strings.TrimSpace(string(out)))
	}
	return nil
}

func (r SystemctlReloader) Start(ctx context.Context, unit string) error {
	cmd := exec.CommandContext(ctx, r.bin(), "start", "--no-block", unit)
	out, err := cmd.CombinedOutput()
	if err != nil {
		return fmt.Errorf("systemctl start --no-block %s: %w (%s)", unit, err, strings.TrimSpace(string(out)))
	}
	return nil
}
