package supervisor

import (
	"context"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/jonasthim/minecraft-server-ui/internal/domain"
	"github.com/jonasthim/minecraft-server-ui/internal/launcher"
)

// An unrecorded exit 0 without a crash report is a server-initiated clean
// stop (in-game /stop); every other unrecorded exit remains crashed.
func TestInspectClassifiesUnrecordedExitByCodeAndCrashReport(t *testing.T) {
	root := t.TempDir()
	p, err := launcher.Paths(root, "test")
	if err != nil {
		t.Fatal(err)
	}
	if err = os.MkdirAll(p.State, 0o700); err != nil {
		t.Fatal(err)
	}
	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	// The current PID with a different start token proves the generation exited.
	identity := domain.ProcessIdentity{InstanceID: "test", PID: os.Getpid(), StartIdentity: "exited-generation", Executable: exe, WorkingDir: p.Server, StartedAt: time.Now().UTC().Add(-time.Hour)}
	s, err := New(Config{DataDir: root, StopTimeout: time.Second})
	if err != nil {
		t.Fatal(err)
	}
	for _, c := range []struct {
		exit launcher.Exit
		want domain.InstanceState
	}{
		{launcher.Exit{ExitCode: 0}, domain.StateStopped},
		{launcher.Exit{ExitCode: 0, CrashReport: true}, domain.StateCrashed},
		{launcher.Exit{ExitCode: 1}, domain.StateCrashed},
		{launcher.Exit{ExitCode: -1}, domain.StateCrashed},
		{launcher.Exit{ExitCode: 0, Deliberate: true, Reason: "operator"}, domain.StateStopped},
	} {
		c.exit.Identity = identity
		c.exit.ExitedAt = time.Now().UTC()
		if err = launcher.WriteJSON(filepath.Join(p.State, "exit.json"), c.exit); err != nil {
			t.Fatal(err)
		}
		o, err := s.Inspect(context.Background(), identity)
		if err != nil || o.State != c.want || o.ProcessRunning || o.Exit == nil {
			t.Fatalf("%+v: observation=%+v err=%v", c.exit, o, err)
		}
	}
}
