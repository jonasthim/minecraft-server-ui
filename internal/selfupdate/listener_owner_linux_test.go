//go:build linux

package selfupdate

import (
	"context"
	"errors"
	"net"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"testing"
	"time"
)

func TestProcListenerScanRealListenerOwnedByThisProcess(t *testing.T) {
	for _, network := range []struct{ net, addr string }{{"tcp4", "127.0.0.1:0"}, {"tcp6", "[::1]:0"}} {
		listener, err := net.Listen(network.net, network.addr)
		if err != nil {
			if network.net == "tcp6" {
				t.Logf("IPv6 loopback unavailable: %v", err)
				continue
			}
			t.Fatal(err)
		}
		port := uint16(listener.Addr().(*net.TCPAddr).Port)
		scan := procListenerScan("/proc")
		if err := verifyManagerListener(context.Background(), scan, port, os.Getpid()); err != nil {
			listener.Close()
			t.Fatalf("%s: own listener rejected: %v", network.net, err)
		}
		// Any other live PID (the test's parent) does not hold the socket.
		err = verifyManagerListener(context.Background(), scan, port, os.Getppid())
		listener.Close()
		if !errors.Is(err, errForeignManagerListener) || !strings.Contains(err.Error(), "socket inode") {
			t.Fatalf("%s: listener owned by this test accepted for parent PID: %v", network.net, err)
		}
		if err := verifyManagerListener(context.Background(), scan, port, os.Getpid()); !errors.Is(err, errManagerListenerPending) {
			t.Fatalf("%s: closed listener must be pending, got %v", network.net, err)
		}
	}
}

// fakeProc builds a /proc subset: net/tcp, net/tcp6 and <pid>/fd socket links.
func fakeProc(t *testing.T, tcp string, fds map[int][]string) string {
	root := t.TempDir()
	if err := os.MkdirAll(filepath.Join(root, "net"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(root, "net", "tcp"), []byte(procTCPHeader+tcp), 0o644); err != nil {
		t.Fatal(err)
	}
	for pid, targets := range fds {
		dir := filepath.Join(root, strconv.Itoa(pid), "fd")
		if err := os.MkdirAll(dir, 0o755); err != nil {
			t.Fatal(err)
		}
		for i, target := range targets {
			if err := os.Symlink(target, filepath.Join(dir, strconv.Itoa(i))); err != nil {
				t.Fatal(err)
			}
		}
	}
	return root
}

func TestProcListenerScanFakeOwnership(t *testing.T) {
	row := func(inode int) string {
		return "   0: 0100007F:1F90 00000000:0000 0A 00000000:00000000 00:00000000 00000000  999        0 " + strconv.Itoa(inode) + " 1 0 100 0 0 10 0\n"
	}
	ctx := context.Background()
	// Manager PID 10 holds the only listener (tcp6 absent: IPv6 disabled).
	root := fakeProc(t, row(500), map[int][]string{10: {"/dev/null", "socket:[500]", "pipe:[3]"}, 20: {"socket:[900]"}})
	if err := verifyManagerListener(ctx, procListenerScan(root), 8080, 10); err != nil {
		t.Fatalf("owner match rejected: %v", err)
	}
	// A squatter (PID 20) holds the listener while the manager holds nothing.
	root = fakeProc(t, row(900), map[int][]string{10: {"socket:[500]"}, 20: {"socket:[900]"}})
	if err := verifyManagerListener(ctx, procListenerScan(root), 8080, 10); !errors.Is(err, errForeignManagerListener) {
		t.Fatalf("squatter accepted: %v", err)
	}
	// Manager listens, but a second listener on the port belongs to someone else.
	root = fakeProc(t, row(500)+row(900), map[int][]string{10: {"socket:[500]"}})
	if err := verifyManagerListener(ctx, procListenerScan(root), 8080, 10); !errors.Is(err, errForeignManagerListener) {
		t.Fatalf("co-listener accepted: %v", err)
	}
	// Vanished MainPID is a retryable failure, never acceptance.
	root = fakeProc(t, row(500), nil)
	if err := verifyManagerListener(ctx, procListenerScan(root), 8080, 10); err == nil || errors.Is(err, errForeignManagerListener) {
		t.Fatalf("missing process fd table: %v", err)
	}
}

func TestOpenRegularStateRejectsFIFOWithoutBlocking(t *testing.T) {
	dir := t.TempDir()
	if err := syscall.Mkfifo(filepath.Join(dir, "challenge.json"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "target.json"), []byte("{}"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink("challenge.json", filepath.Join(dir, "link.json")); err != nil {
		t.Fatal(err)
	}
	root, err := os.OpenRoot(dir)
	if err != nil {
		t.Fatal(err)
	}
	defer root.Close()
	done := make(chan error, 1)
	go func() {
		// Simulates the post-Lstat swap: the open itself must not block on a
		// FIFO with no writer, and the handle must be rejected as non-regular.
		f, _, err := openRegularState(root, "challenge.json")
		if f != nil {
			f.Close()
		}
		done <- err
	}()
	select {
	case err := <-done:
		if err == nil {
			t.Fatal("FIFO accepted as update state")
		}
	case <-time.After(5 * time.Second):
		t.Fatal("opening a FIFO blocked the reader")
	}
	// A swap to a symlink that resolves to the FIFO must not block either.
	go func() {
		f, _, err := openRegularState(root, "link.json")
		if f != nil {
			f.Close()
		}
		done <- err
	}()
	select {
	case err := <-done:
		if err == nil {
			t.Fatal("FIFO behind a symlink accepted")
		}
	case <-time.After(5 * time.Second):
		t.Fatal("opening a FIFO through a symlink blocked the reader")
	}
	f, info, err := openRegularState(root, "target.json")
	if err != nil || !info.Mode().IsRegular() {
		t.Fatalf("regular file rejected: %v", err)
	}
	f.Close()
	for _, name := range []string{"challenge.json", "link.json"} {
		if _, err := readChecked(context.Background(), root, name, 4096); err == nil {
			t.Fatalf("readChecked accepted %s", name)
		}
	}
	if body, err := readChecked(context.Background(), root, "target.json", 4096); err != nil || string(body) != "{}" {
		t.Fatalf("regular state unreadable: %q %v", body, err)
	}
}
