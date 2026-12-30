package main

import (
	"fmt"
	"os"
	"os/user"
	"path/filepath"
	"strconv"
)

func resolveGroupID(groupName string) (int, error) {
	if groupName == "" {
		return -1, nil
	}
	g, err := user.LookupGroup(groupName)
	if err != nil {
		return -1, fmt.Errorf("lookup group %q: %w", groupName, err)
	}
	gid, err := strconv.Atoi(g.Gid)
	if err != nil {
		return -1, fmt.Errorf("parse gid %q for group %q: %w", g.Gid, groupName, err)
	}
	return gid, nil
}

// atomicWriteFile writes data to a temporary file in the destination directory,
// sets permissions and optional group ownership, fsyncs, and renames atomically.
func atomicWriteFile(path string, data []byte, mode os.FileMode, gid int) error {
	dir := filepath.Dir(path)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return fmt.Errorf("mkdir %q: %w", dir, err)
	}

	tmp, err := os.CreateTemp(dir, "."+filepath.Base(path)+".tmp-*")
	if err != nil {
		return fmt.Errorf("create temp file in %q: %w", dir, err)
	}
	tmpName := tmp.Name()
	cleanup := true
	defer func() {
		if cleanup {
			_ = os.Remove(tmpName)
		}
	}()

	if err := tmp.Chmod(mode); err != nil {
		_ = tmp.Close()
		return fmt.Errorf("chmod temp file %q: %w", tmpName, err)
	}
	if gid >= 0 {
		if err := tmp.Chown(-1, gid); err != nil {
			_ = tmp.Close()
			return fmt.Errorf("chown temp file %q to gid %d: %w", tmpName, gid, err)
		}
	}
	if _, err := tmp.Write(data); err != nil {
		_ = tmp.Close()
		return fmt.Errorf("write temp file %q: %w", tmpName, err)
	}
	if err := tmp.Sync(); err != nil {
		_ = tmp.Close()
		return fmt.Errorf("sync temp file %q: %w", tmpName, err)
	}
	if err := tmp.Close(); err != nil {
		return fmt.Errorf("close temp file %q: %w", tmpName, err)
	}

	if err := os.Rename(tmpName, path); err != nil {
		return fmt.Errorf("rename %q -> %q: %w", tmpName, path, err)
	}
	cleanup = false

	if d, err := os.Open(dir); err == nil {
		_ = d.Sync()
		_ = d.Close()
	}
	return nil
}

func ensureDir(path string, mode os.FileMode, gid int) error {
	if err := os.MkdirAll(path, mode); err != nil {
		return fmt.Errorf("mkdir %q: %w", path, err)
	}
	if err := os.Chmod(path, mode); err != nil {
		return fmt.Errorf("chmod %q: %w", path, err)
	}
	if gid >= 0 {
		if err := os.Chown(path, -1, gid); err != nil {
			return fmt.Errorf("chown %q to gid %d: %w", path, gid, err)
		}
	}
	return nil
}
