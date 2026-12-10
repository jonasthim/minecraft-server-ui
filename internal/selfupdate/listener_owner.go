package selfupdate

import (
	"bufio"
	"context"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"strconv"
	"strings"
)

// managerReadinessPort is the only manager port native activation supports
// (see NewNative: custom MINECRAFT_UI_ADDR deployments are refused).
const managerReadinessPort uint16 = 8080

// errForeignManagerListener marks a readiness attempt that found the manager
// port held by a process other than the verified service MainPID. Game units
// run as the manager account, so a hostile mod could squat the port while the
// manager is stopped and receive the readiness nonce. Readiness fails closed.
var errForeignManagerListener = errors.New("manager port listener is not owned by the verified manager process")

// errManagerListenerPending means no TCP listener exists on the port yet.
var errManagerListenerPending = errors.New("manager port has no listener yet")

// portListener is one TCP socket in LISTEN state on the inspected port.
// Owned reports whether the expected process holds it. Owner is a diagnostic
// identity (Windows PID or Linux socket inode) for the error message only.
type portListener struct {
	Owned bool
	Owner string
}

// listenerScan reports every TCP listener (IPv4 and IPv6, any local address)
// on port and whether pid owns each one. The production scanners read
// /proc (Linux) or GetExtendedTcpTable (Windows); tests substitute fakes.
type listenerScan func(ctx context.Context, port uint16, pid int) ([]portListener, error)

// verifyManagerListener accepts readiness only when at least one listener
// exists on port and every listener on port belongs to pid. Any listener on
// the port, regardless of local address, owned by another process returns an
// error wrapping errForeignManagerListener.
func verifyManagerListener(ctx context.Context, scan listenerScan, port uint16, pid int) error {
	if pid < 1 {
		return errors.New("manager process identity unavailable for listener verification")
	}
	listeners, err := scan(ctx, port, pid)
	if err != nil {
		return fmt.Errorf("inspect manager port %d listeners: %w", port, err)
	}
	owned := 0
	for _, listener := range listeners {
		if !listener.Owned {
			return fmt.Errorf("%w: port %d is held by %s, expected manager PID %d", errForeignManagerListener, port, listener.Owner, pid)
		}
		owned++
	}
	if owned == 0 {
		return errManagerListenerPending
	}
	return nil
}

// procTCPListener is a LISTEN row from /proc/net/tcp or /proc/net/tcp6.
type procTCPListener struct {
	Port  uint16
	Inode uint64
}

// parseProcNetTCP returns the LISTEN rows of a /proc/net/tcp{,6} table whose
// local port equals port. Malformed rows fail closed instead of being skipped.
func parseProcNetTCP(r io.Reader, port uint16) ([]procTCPListener, error) {
	scanner := bufio.NewScanner(io.LimitReader(r, 64<<20))
	scanner.Buffer(make([]byte, 0, 4096), 64*1024)
	var result []procTCPListener
	header := true
	for scanner.Scan() {
		line := scanner.Text()
		if header {
			header = false
			if !strings.Contains(line, "local_address") {
				return nil, errors.New("unrecognized /proc TCP table header")
			}
			continue
		}
		if strings.TrimSpace(line) == "" {
			continue
		}
		fields := strings.Fields(line)
		if len(fields) < 10 {
			return nil, errors.New("malformed /proc TCP table row")
		}
		_, portHex, ok := strings.Cut(fields[1], ":")
		if !ok || len(portHex) != 4 {
			return nil, errors.New("malformed /proc TCP local address")
		}
		localPort, err := strconv.ParseUint(portHex, 16, 16)
		if err != nil {
			return nil, errors.New("malformed /proc TCP local port")
		}
		// 0A is TCP_LISTEN.
		if fields[3] != "0A" || uint16(localPort) != port {
			continue
		}
		inode, err := strconv.ParseUint(fields[9], 10, 64)
		if err != nil {
			return nil, errors.New("malformed /proc TCP socket inode")
		}
		result = append(result, procTCPListener{Port: port, Inode: inode})
	}
	if err := scanner.Err(); err != nil {
		return nil, err
	}
	if header {
		return nil, errors.New("empty /proc TCP table")
	}
	return result, nil
}

// procSocketInode parses an fd readlink target of the form "socket:[N]".
func procSocketInode(target string) (uint64, bool) {
	rest, ok := strings.CutPrefix(target, "socket:[")
	if !ok {
		return 0, false
	}
	digits, ok := strings.CutSuffix(rest, "]")
	if !ok {
		return 0, false
	}
	inode, err := strconv.ParseUint(digits, 10, 64)
	return inode, err == nil && inode != 0
}

// classifyProcListeners marks each listener as owned when its socket inode is
// held by the expected process. Inode 0 (orphaned) is never owned.
func classifyProcListeners(listeners []procTCPListener, held map[uint64]bool) []portListener {
	result := make([]portListener, 0, len(listeners))
	for _, listener := range listeners {
		result = append(result, portListener{Owned: listener.Inode != 0 && held[listener.Inode], Owner: "socket inode " + strconv.FormatUint(listener.Inode, 10)})
	}
	return result
}

// Windows MIB_TCPROW_OWNER_PID / MIB_TCP6ROW_OWNER_PID layout, as returned by
// GetExtendedTcpTable(TCP_TABLE_OWNER_PID_LISTENER). Parsed here, outside the
// Windows build, so the table decoding is tested on every platform.
const (
	windowsTCPRowSize     = 24
	windowsTCP6RowSize    = 56
	windowsTCPStateListen = 2
)

// parseWindowsTCPTable decodes a GetExtendedTcpTable owner-PID listener table
// and returns the LISTEN rows on port, owned when the owning PID equals pid.
func parseWindowsTCPTable(table []byte, ipv6 bool, port uint16, pid int) ([]portListener, error) {
	if len(table) < 4 {
		return nil, errors.New("truncated Windows TCP table")
	}
	count := uint64(binary.LittleEndian.Uint32(table))
	rowSize, portOffset, stateOffset, pidOffset := uint64(windowsTCPRowSize), 8, 0, 20
	if ipv6 {
		rowSize, portOffset, stateOffset, pidOffset = windowsTCP6RowSize, 20, 48, 52
	}
	if count > (uint64(len(table))-4)/rowSize {
		return nil, errors.New("truncated Windows TCP table rows")
	}
	var result []portListener
	for i := uint64(0); i < count; i++ {
		row := table[4+i*rowSize : 4+(i+1)*rowSize]
		// dwLocalPort holds the port in network byte order in its low 16 bits.
		localPort := uint16(row[portOffset])<<8 | uint16(row[portOffset+1])
		state := binary.LittleEndian.Uint32(row[stateOffset:])
		owner := binary.LittleEndian.Uint32(row[pidOffset:])
		if localPort != port || state != windowsTCPStateListen {
			continue
		}
		result = append(result, portListener{Owned: pid > 0 && uint64(owner) == uint64(pid), Owner: "PID " + strconv.FormatUint(uint64(owner), 10)})
	}
	return result, nil
}
