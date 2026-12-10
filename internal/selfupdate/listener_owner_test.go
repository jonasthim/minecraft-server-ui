package selfupdate

import (
	"bytes"
	"context"
	"encoding/binary"
	"errors"
	"os"
	"strconv"
	"strings"
	"testing"
)

func fixedScan(listeners []portListener, err error) listenerScan {
	return func(context.Context, uint16, int) ([]portListener, error) { return listeners, err }
}

func TestVerifyManagerListenerAcceptsOnlyOwnedListeners(t *testing.T) {
	ctx := context.Background()
	if err := verifyManagerListener(ctx, fixedScan([]portListener{{Owned: true, Owner: "a"}, {Owned: true, Owner: "b"}}, nil), 8080, 42); err != nil {
		t.Fatalf("owned listeners rejected: %v", err)
	}
	err := verifyManagerListener(ctx, fixedScan([]portListener{{Owned: true, Owner: "PID 42"}, {Owned: false, Owner: "PID 666"}}, nil), 8080, 42)
	if !errors.Is(err, errForeignManagerListener) || !strings.Contains(err.Error(), "PID 666") || !strings.Contains(err.Error(), "expected manager PID 42") {
		t.Fatalf("foreign listener accepted or unclear: %v", err)
	}
	if err := verifyManagerListener(ctx, fixedScan(nil, nil), 8080, 42); !errors.Is(err, errManagerListenerPending) {
		t.Fatalf("missing listener must be pending, got %v", err)
	}
	if err := verifyManagerListener(ctx, fixedScan(nil, errors.New("boom")), 8080, 42); err == nil || errors.Is(err, errForeignManagerListener) {
		t.Fatalf("scan failure must be a retryable rejection, got %v", err)
	}
	if err := verifyManagerListener(ctx, fixedScan([]portListener{{Owned: true}}, nil), 8080, 0); err == nil {
		t.Fatal("missing MainPID accepted")
	}
}

const procTCPHeader = "  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode\n"

func TestParseProcNetTCPSelectsListenersOnPort(t *testing.T) {
	table := procTCPHeader +
		"   0: 0100007F:1F90 00000000:0000 0A 00000000:00000000 00:00000000 00000000  1000        0 111 1 0000000000000000 100 0 0 10 0\n" +
		"   1: 00000000:1F90 00000000:0000 0A 00000000:00000000 00:00000000 00000000  1000        0 222 1 0000000000000000 100 0 0 10 0\n" +
		"   2: 0100007F:1F90 0100007F:C350 01 00000000:00000000 00:00000000 00000000  1000        0 333 1 0000000000000000 20 4 30 10 -1\n" +
		"   3: 0100007F:6DDD 00000000:0000 0A 00000000:00000000 00:00000000 00000000  1000        0 444 1 0000000000000000 100 0 0 10 0\n"
	rows, err := parseProcNetTCP(strings.NewReader(table), 8080)
	if err != nil || len(rows) != 2 || rows[0].Inode != 111 || rows[1].Inode != 222 {
		t.Fatalf("rows=%+v err=%v", rows, err)
	}
	tcp6 := "  sl  local_address                         remote_address                        st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode\n" +
		"   0: 00000000000000000000000000000000:1F90 00000000000000000000000000000000:0000 0A 00000000:00000000 00:00000000 00000000  1000        0 555 1 0000000000000000 100 0 0 10 0\n"
	rows, err = parseProcNetTCP(strings.NewReader(tcp6), 8080)
	if err != nil || len(rows) != 1 || rows[0].Inode != 555 {
		t.Fatalf("tcp6 rows=%+v err=%v", rows, err)
	}
	for _, bad := range []string{
		"",
		"garbage\n",
		procTCPHeader + "   0: 0100007F:1F90 00000000:0000 0A\n",
		procTCPHeader + "   0: 0100007F 00000000:0000 0A 0:0 00:0 0 1000 0 111\n",
		procTCPHeader + "   0: 0100007F:1F90 00000000:0000 0A 0:0 00:0 0 1000 0 notanumber\n",
	} {
		if _, err := parseProcNetTCP(strings.NewReader(bad), 8080); err == nil {
			t.Fatalf("malformed table accepted: %q", bad)
		}
	}
}

func TestProcSocketInodeAndClassification(t *testing.T) {
	if inode, ok := procSocketInode("socket:[12345]"); !ok || inode != 12345 {
		t.Fatal("socket link not parsed")
	}
	for _, bad := range []string{"pipe:[1]", "socket:[]", "socket:[0]", "socket:[12", "/dev/null", "anon_inode:[eventpoll]"} {
		if _, ok := procSocketInode(bad); ok {
			t.Fatalf("accepted %q", bad)
		}
	}
	got := classifyProcListeners([]procTCPListener{{Port: 8080, Inode: 1}, {Port: 8080, Inode: 2}, {Port: 8080, Inode: 0}}, map[uint64]bool{1: true, 0: true})
	if len(got) != 3 || !got[0].Owned || got[1].Owned || got[2].Owned || got[1].Owner != "socket inode 2" {
		t.Fatalf("classification %+v", got)
	}
}

func windowsTable(rowSize int, rows ...[]byte) []byte {
	table := make([]byte, 4, 4+rowSize*len(rows))
	binary.LittleEndian.PutUint32(table, uint32(len(rows)))
	for _, row := range rows {
		table = append(table, row...)
	}
	return table
}

func windowsRow4(port uint16, state, pid uint32) []byte {
	row := make([]byte, windowsTCPRowSize)
	binary.LittleEndian.PutUint32(row[0:], state)
	copy(row[4:], []byte{127, 0, 0, 1})
	row[8], row[9] = byte(port>>8), byte(port)
	binary.LittleEndian.PutUint32(row[20:], pid)
	return row
}

func windowsRow6(port uint16, state, pid uint32) []byte {
	row := make([]byte, windowsTCP6RowSize)
	row[15] = 1 // ::1
	row[20], row[21] = byte(port>>8), byte(port)
	binary.LittleEndian.PutUint32(row[48:], state)
	binary.LittleEndian.PutUint32(row[52:], pid)
	return row
}

func TestParseWindowsTCPTableMatchesOwningPID(t *testing.T) {
	table := windowsTable(windowsTCPRowSize, windowsRow4(8080, windowsTCPStateListen, 42), windowsRow4(8081, windowsTCPStateListen, 666), windowsRow4(8080, 5, 666))
	got, err := parseWindowsTCPTable(table, false, 8080, 42)
	if err != nil || len(got) != 1 || !got[0].Owned {
		t.Fatalf("owner match rejected: %+v %v", got, err)
	}
	if err := verifyManagerListener(context.Background(), fixedScan(got, nil), 8080, 42); err != nil {
		t.Fatal(err)
	}
	table = windowsTable(windowsTCPRowSize, windowsRow4(8080, windowsTCPStateListen, 666))
	got, err = parseWindowsTCPTable(table, false, 8080, 42)
	if err != nil || len(got) != 1 || got[0].Owned || got[0].Owner != "PID 666" {
		t.Fatalf("foreign owner accepted: %+v %v", got, err)
	}
	if err := verifyManagerListener(context.Background(), fixedScan(got, nil), 8080, 42); !errors.Is(err, errForeignManagerListener) {
		t.Fatalf("foreign owner passed verification: %v", err)
	}
	table6 := windowsTable(windowsTCP6RowSize, windowsRow6(8080, windowsTCPStateListen, 42), windowsRow6(8080, windowsTCPStateListen, 7))
	got, err = parseWindowsTCPTable(table6, true, 8080, 42)
	if err != nil || len(got) != 2 || !got[0].Owned || got[1].Owned {
		t.Fatalf("ipv6 table %+v %v", got, err)
	}
	if _, err := parseWindowsTCPTable([]byte{1, 0}, false, 8080, 42); err == nil {
		t.Fatal("truncated header accepted")
	}
	truncated := windowsTable(windowsTCPRowSize, windowsRow4(8080, windowsTCPStateListen, 42))
	binary.LittleEndian.PutUint32(truncated, 2)
	if _, err := parseWindowsTCPTable(truncated, false, 8080, 42); err == nil {
		t.Fatal("truncated rows accepted")
	}
	huge := windowsTable(windowsTCPRowSize)
	binary.LittleEndian.PutUint32(huge, ^uint32(0))
	if _, err := parseWindowsTCPTable(huge, false, 8080, 42); err == nil {
		t.Fatal("oversized count accepted")
	}
}

func TestGameUnitDeniesBindingTheManagerPort(t *testing.T) {
	game, err := os.ReadFile("../../deploy/linux/minecraft@.service")
	if err != nil {
		t.Fatal(err)
	}
	manager, err := os.ReadFile("../../deploy/linux/minecraft-ui.service")
	if err != nil {
		t.Fatal(err)
	}
	// Windows checkouts may convert unit files to CRLF.
	game = bytes.ReplaceAll(game, []byte("\r\n"), []byte("\n"))
	manager = bytes.ReplaceAll(manager, []byte("\r\n"), []byte("\n"))
	port := strconv.Itoa(int(managerReadinessPort))
	if !strings.Contains(string(manager), "\nEnvironment=MINECRAFT_UI_ADDR=127.0.0.1:"+port+"\n") {
		t.Fatal("manager unit no longer binds the canonical readiness port")
	}
	deny := "\nSocketBindDeny=tcp:" + port + "\n"
	if strings.Count(string(game), deny) != 1 || strings.Contains(string(game), "SocketBindAllow=") {
		t.Fatal("game unit must deny binding the manager port")
	}
	service := string(game)[strings.Index(string(game), "[Service]"):]
	if strings.Index(service, deny) < 0 || !strings.Contains(service[strings.Index(service, deny):], "[Install]") {
		t.Fatal("SocketBindDeny must live in the [Service] section")
	}
}
