package launcher

import (
	"os"
	"path/filepath"
	"testing"
	"time"
)

func TestCrashReportSinceRequiresFreshRegularFile(t *testing.T) {
	start := time.Now().UTC().Add(-time.Minute).Truncate(time.Second)
	work := t.TempDir()
	if crashReportSince(work, start) {
		t.Fatal("missing crash-reports directory counted as a crash report")
	}
	dir := filepath.Join(work, "crash-reports")
	if err := os.Mkdir(dir, 0o700); err != nil {
		t.Fatal(err)
	}
	old := filepath.Join(dir, "crash-old-server.txt")
	if err := os.WriteFile(old, []byte("x"), 0o600); err != nil {
		t.Fatal(err)
	}
	stale := start.Add(-time.Hour)
	if err := os.Chtimes(old, stale, stale); err != nil {
		t.Fatal(err)
	}
	if crashReportSince(work, start) {
		t.Fatal("crash report older than the process start counted")
	}
	// A fresh directory is not a report.
	if err := os.Mkdir(filepath.Join(dir, "fresh-dir"), 0o700); err != nil {
		t.Fatal(err)
	}
	if crashReportSince(work, start) {
		t.Fatal("directory counted as a crash report")
	}
	// A symlink to a fresh file is ignored, wherever it points.
	outside := filepath.Join(t.TempDir(), "fresh.txt")
	if err := os.WriteFile(outside, []byte("x"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(outside, filepath.Join(dir, "crash-link-server.txt")); err == nil {
		if crashReportSince(work, start) {
			t.Fatal("symlinked crash report counted")
		}
	} else {
		t.Logf("symlink unavailable on this host: %v", err)
	}
	fresh := filepath.Join(dir, "crash-new-server.txt")
	if err := os.WriteFile(fresh, []byte("x"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.Chtimes(fresh, start, start); err != nil {
		t.Fatal(err)
	}
	if !crashReportSince(work, start) {
		t.Fatal("crash report written at the process start was missed")
	}
}

func TestCrashReportsDirectorySymlinkIgnored(t *testing.T) {
	start := time.Now().UTC().Add(-time.Minute)
	target := t.TempDir()
	if err := os.WriteFile(filepath.Join(target, "crash-server.txt"), []byte("x"), 0o600); err != nil {
		t.Fatal(err)
	}
	work := t.TempDir()
	if err := os.Symlink(target, filepath.Join(work, "crash-reports")); err != nil {
		t.Skipf("symlink unavailable on this host: %v", err)
	}
	if crashReportSince(work, start) {
		t.Fatal("symlinked crash-reports directory followed")
	}
}

func TestCleanServerStopRule(t *testing.T) {
	for _, c := range []struct {
		exit  Exit
		clean bool
	}{
		{Exit{ExitCode: 0}, true},
		{Exit{ExitCode: 0, CrashReport: true}, false},
		{Exit{ExitCode: 1}, false},
		{Exit{ExitCode: -1}, false},
		{Exit{ExitCode: 0, Deliberate: true}, false},
	} {
		if got := c.exit.CleanServerStop(); got != c.clean {
			t.Errorf("%+v: CleanServerStop()=%v", c.exit, got)
		}
	}
}
