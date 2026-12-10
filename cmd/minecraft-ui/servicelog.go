package main

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"sync"
)

// rotatingLog is a size-bounded append-only manager log. A native service has
// no attached console, so structured logs would otherwise be discarded. It
// keeps the active file and one predecessor, each at most limit bytes.
type rotatingLog struct {
	mu    sync.Mutex
	path  string
	limit int64
	file  *os.File
	size  int64
}

const (
	serviceLogLimit = 8 << 20
	serviceLogName  = "manager.log"
)

func openRotatingLog(dataDir string, limit int64) (*rotatingLog, error) {
	if !filepath.IsAbs(dataDir) || limit <= 0 {
		return nil, errors.New("invalid service log location")
	}
	dir := filepath.Join(dataDir, "logs")
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return nil, fmt.Errorf("create service log directory: %w", err)
	}
	info, err := os.Lstat(dir)
	if err != nil {
		return nil, err
	}
	if !info.IsDir() || info.Mode()&os.ModeSymlink != 0 {
		return nil, errors.New("service log directory is not a plain directory")
	}
	l := &rotatingLog{path: filepath.Join(dir, serviceLogName), limit: limit}
	if err = l.open(); err != nil {
		return nil, err
	}
	return l, nil
}

func (l *rotatingLog) open() error {
	if info, err := os.Lstat(l.path); err == nil && !info.Mode().IsRegular() {
		return errors.New("service log is not a regular file")
	}
	f, err := os.OpenFile(l.path, os.O_WRONLY|os.O_CREATE|os.O_APPEND, 0o600)
	if err != nil {
		return fmt.Errorf("open service log: %w", err)
	}
	info, err := f.Stat()
	if err != nil {
		f.Close()
		return err
	}
	l.file, l.size = f, info.Size()
	return nil
}

func (l *rotatingLog) rotate() error {
	err := l.file.Close()
	l.file = nil
	if err != nil {
		return err
	}
	previous := l.path + ".1"
	if err := os.Remove(previous); err != nil && !os.IsNotExist(err) {
		return err
	}
	if err := os.Rename(l.path, previous); err != nil {
		return err
	}
	return l.open()
}

func (l *rotatingLog) Write(p []byte) (int, error) {
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.file == nil {
		return 0, os.ErrClosed
	}
	if l.size > 0 && l.size+int64(len(p)) > l.limit {
		if err := l.rotate(); err != nil {
			// Keep logging into the current file rather than losing records.
			if l.file == nil {
				if e := l.open(); e != nil {
					return 0, errors.Join(err, e)
				}
			}
		}
	}
	if int64(len(p)) > l.limit {
		p = p[:l.limit]
	}
	n, err := l.file.Write(p)
	l.size += int64(n)
	return n, err
}

func (l *rotatingLog) Close() error {
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.file == nil {
		return nil
	}
	err := l.file.Close()
	l.file = nil
	return err
}
