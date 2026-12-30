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

type stagedFile struct {
	tmpPath  string
	destPath string
}

// stageTempFile writes data into a fsynced temporary file in the destination directory
// with group ownership and permissions already set, ready for atomic rename.
func stageTempFile(destPath string, data []byte, mode os.FileMode, gid int) (*stagedFile, error) {
	dir := filepath.Dir(destPath)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return nil, fmt.Errorf("mkdir %q: %w", dir, err)
	}

	tmp, err := os.CreateTemp(dir, "."+filepath.Base(destPath)+".tmp-*")
	if err != nil {
		return nil, fmt.Errorf("create temp file in %q: %w", dir, err)
	}
	tmpName := tmp.Name()
	cleanup := true
	defer func() {
		if cleanup {
			_ = os.Remove(tmpName)
		}
	}()

	// Chown before Chmod so chown cannot clear special mode bits.
	if gid >= 0 {
		if err := tmp.Chown(-1, gid); err != nil {
			_ = tmp.Close()
			return nil, fmt.Errorf("chown temp file %q to gid %d: %w", tmpName, gid, err)
		}
	}
	if err := tmp.Chmod(mode); err != nil {
		_ = tmp.Close()
		return nil, fmt.Errorf("chmod temp file %q: %w", tmpName, err)
	}
	if _, err := tmp.Write(data); err != nil {
		_ = tmp.Close()
		return nil, fmt.Errorf("write temp file %q: %w", tmpName, err)
	}
	if err := tmp.Sync(); err != nil {
		_ = tmp.Close()
		return nil, fmt.Errorf("sync temp file %q: %w", tmpName, err)
	}
	if err := tmp.Close(); err != nil {
		return nil, fmt.Errorf("close temp file %q: %w", tmpName, err)
	}

	cleanup = false
	return &stagedFile{tmpPath: tmpName, destPath: destPath}, nil
}

func (s *stagedFile) cleanup() {
	if s != nil && s.tmpPath != "" {
		_ = os.Remove(s.tmpPath)
		s.tmpPath = ""
	}
}

func syncDir(dir string) {
	if d, err := os.Open(dir); err == nil {
		_ = d.Sync()
		_ = d.Close()
	}
}

// atomicWriteFile writes data to a temporary file in the destination directory,
// sets group ownership and permissions, fsyncs, and renames atomically.
func atomicWriteFile(path string, data []byte, mode os.FileMode, gid int) error {
	sf, err := stageTempFile(path, data, mode, gid)
	if err != nil {
		return err
	}
	if err := os.Rename(sf.tmpPath, sf.destPath); err != nil {
		sf.cleanup()
		return fmt.Errorf("rename %q -> %q: %w", sf.tmpPath, sf.destPath, err)
	}
	syncDir(filepath.Dir(path))
	return nil
}

type fileSpec struct {
	path string
	data []byte
	mode os.FileMode
	gid  int
}

// atomicWriteFileSet stages and fsyncs all files before performing any renames,
// eliminating ENOSPC mid-set corruption and shrinking the multi-file rename window
// to back-to-back syscalls. Returns partialRename=true if any rename succeeded before
// an error occurred so callers know disk state may be torn.
func atomicWriteFileSet(files []fileSpec) (partialRename bool, err error) {
	staged := make([]*stagedFile, 0, len(files))
	cleanupAll := func() {
		for _, sf := range staged {
			sf.cleanup()
		}
	}

	for _, f := range files {
		sf, err := stageTempFile(f.path, f.data, f.mode, f.gid)
		if err != nil {
			cleanupAll()
			return false, err
		}
		staged = append(staged, sf)
	}

	dirs := make(map[string]struct{}, len(staged))
	for i, sf := range staged {
		if err := os.Rename(sf.tmpPath, sf.destPath); err != nil {
			for _, rem := range staged[i:] {
				rem.cleanup()
			}
			return i > 0, fmt.Errorf("rename %q -> %q: %w", sf.tmpPath, sf.destPath, err)
		}
		sf.tmpPath = ""
		dirs[filepath.Dir(sf.destPath)] = struct{}{}
	}

	for dir := range dirs {
		syncDir(dir)
	}
	return false, nil
}

func ensureDir(path string, mode os.FileMode, gid int) error {
	if err := os.MkdirAll(path, mode); err != nil {
		return fmt.Errorf("mkdir %q: %w", path, err)
	}
	if gid >= 0 {
		if err := os.Chown(path, -1, gid); err != nil {
			return fmt.Errorf("chown %q to gid %d: %w", path, gid, err)
		}
	}
	if err := os.Chmod(path, mode); err != nil {
		return fmt.Errorf("chmod %q: %w", path, err)
	}
	return nil
}
