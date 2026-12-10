//go:build linux

package selfupdate

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"strconv"
)

// VerifyLinuxManagerListener proves that every TCP listener on the canonical
// manager port is a socket held by pid (the verified manager MainPID). It is
// exported for the native installer's maintenance readiness gate.
func VerifyLinuxManagerListener(ctx context.Context, pid int) error {
	return verifyManagerListener(ctx, procListenerScan("/proc"), managerReadinessPort, pid)
}

// IsForeignManagerListener reports whether err rejected a squatted manager port.
func IsForeignManagerListener(err error) bool { return errors.Is(err, errForeignManagerListener) }

// procListenerScan matches LISTEN socket inodes from <procRoot>/net/tcp{,6}
// (the reader's network namespace, which game units and the manager share)
// against the socket links in <procRoot>/<pid>/fd.
func procListenerScan(procRoot string) listenerScan {
	return func(ctx context.Context, port uint16, pid int) ([]portListener, error) {
		var listeners []procTCPListener
		for _, table := range []string{"net/tcp", "net/tcp6"} {
			if err := ctx.Err(); err != nil {
				return nil, err
			}
			file, err := os.Open(filepath.Join(procRoot, table))
			if err != nil {
				if table == "net/tcp6" && errors.Is(err, os.ErrNotExist) {
					continue // IPv6 disabled on this host.
				}
				return nil, err
			}
			rows, err := parseProcNetTCP(file, port)
			closeErr := file.Close()
			if err != nil {
				return nil, err
			}
			if closeErr != nil {
				return nil, closeErr
			}
			listeners = append(listeners, rows...)
		}
		if len(listeners) == 0 {
			return nil, nil
		}
		held, err := procSocketInodes(ctx, filepath.Join(procRoot, strconv.Itoa(pid), "fd"))
		if err != nil {
			return nil, err
		}
		return classifyProcListeners(listeners, held), nil
	}
}

func procSocketInodes(ctx context.Context, fdDir string) (map[uint64]bool, error) {
	entries, err := os.ReadDir(fdDir)
	if err != nil {
		return nil, err
	}
	held := make(map[uint64]bool)
	for _, entry := range entries {
		if err := ctx.Err(); err != nil {
			return nil, err
		}
		target, err := os.Readlink(filepath.Join(fdDir, entry.Name()))
		if err != nil {
			if errors.Is(err, os.ErrNotExist) {
				continue // Descriptor closed while scanning.
			}
			return nil, err
		}
		if inode, ok := procSocketInode(target); ok {
			held[inode] = true
		}
	}
	return held, nil
}
