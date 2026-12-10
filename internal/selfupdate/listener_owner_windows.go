//go:build windows

package selfupdate

import (
	"context"
	"errors"
	"fmt"
	"unsafe"

	"golang.org/x/sys/windows"
)

var (
	modIPHelper             = windows.NewLazySystemDLL("iphlpapi.dll")
	procGetExtendedTcpTable = modIPHelper.NewProc("GetExtendedTcpTable")
)

const windowsTCPTableOwnerPIDListener = 3 // TCP_TABLE_OWNER_PID_LISTENER

// windowsListenerScan reads the IPv4 and IPv6 owner-PID listener tables and
// reports every listener on port with its owning PID.
func windowsListenerScan(ctx context.Context, port uint16, pid int) ([]portListener, error) {
	var result []portListener
	for _, family := range []struct {
		af   uint32
		ipv6 bool
	}{{windows.AF_INET, false}, {windows.AF_INET6, true}} {
		if err := ctx.Err(); err != nil {
			return nil, err
		}
		table, err := windowsTCPListenerTable(family.af)
		if err != nil {
			return nil, err
		}
		rows, err := parseWindowsTCPTable(table, family.ipv6, port, pid)
		if err != nil {
			return nil, err
		}
		result = append(result, rows...)
	}
	return result, nil
}

func windowsTCPListenerTable(af uint32) ([]byte, error) {
	if err := procGetExtendedTcpTable.Find(); err != nil {
		return nil, fmt.Errorf("locate GetExtendedTcpTable: %w", err)
	}
	size := uint32(4096)
	// The table can grow between the size query and the copy; retry a bounded
	// number of times with the size the API reports.
	for attempt := 0; attempt < 8; attempt++ {
		if size < 4 || size > 64<<20 {
			return nil, errors.New("GetExtendedTcpTable reported an implausible size")
		}
		buffer := make([]uint32, (size+3)/4) // DWORD-aligned table storage.
		r, _, _ := procGetExtendedTcpTable.Call(uintptr(unsafe.Pointer(&buffer[0])), uintptr(unsafe.Pointer(&size)), 0, uintptr(af), windowsTCPTableOwnerPIDListener, 0)
		switch windows.Errno(r) {
		case windows.ERROR_SUCCESS:
			bytes := unsafe.Slice((*byte)(unsafe.Pointer(&buffer[0])), len(buffer)*4)
			if int(size) > len(bytes) {
				return nil, errors.New("GetExtendedTcpTable size exceeds buffer")
			}
			return append([]byte(nil), bytes[:size]...), nil
		case windows.ERROR_INSUFFICIENT_BUFFER:
			continue
		default:
			return nil, fmt.Errorf("GetExtendedTcpTable: %w", windows.Errno(r))
		}
	}
	return nil, errors.New("GetExtendedTcpTable table kept growing")
}
