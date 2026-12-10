package main

import (
	"bytes"
	"os"
	"path/filepath"
	"testing"
)

func TestRotatingLogKeepsActiveAndOnePredecessorWithinLimit(t *testing.T) {
	root := t.TempDir()
	l, err := openRotatingLog(root, 64)
	if err != nil {
		t.Fatal(err)
	}
	defer l.Close()
	line := bytes.Repeat([]byte("a"), 30)
	for i := 0; i < 10; i++ {
		if _, err = l.Write(append(line, '\n')); err != nil {
			t.Fatal(err)
		}
	}
	active, err := os.ReadFile(filepath.Join(root, "logs", serviceLogName))
	if err != nil {
		t.Fatal(err)
	}
	previous, err := os.ReadFile(filepath.Join(root, "logs", serviceLogName+".1"))
	if err != nil {
		t.Fatal(err)
	}
	if len(active) == 0 || len(active) > 64 || len(previous) == 0 || len(previous) > 64 {
		t.Fatalf("active=%d previous=%d", len(active), len(previous))
	}
	entries, _ := os.ReadDir(filepath.Join(root, "logs"))
	if len(entries) != 2 {
		t.Fatalf("unexpected log files: %d", len(entries))
	}
	if info, _ := os.Stat(filepath.Join(root, "logs", serviceLogName)); info.Mode().Perm()&0o077 != 0 && os.PathSeparator == '/' {
		t.Fatalf("service log is not private: %v", info.Mode())
	}
}

func TestRotatingLogAppendsAcrossReopenAndTruncatesOversizedRecords(t *testing.T) {
	root := t.TempDir()
	l, err := openRotatingLog(root, 16)
	if err != nil {
		t.Fatal(err)
	}
	if _, err = l.Write([]byte("first\n")); err != nil {
		t.Fatal(err)
	}
	l.Close()
	if _, err = l.Write([]byte("closed\n")); err == nil {
		t.Fatal("write after close succeeded")
	}
	l, err = openRotatingLog(root, 16)
	if err != nil {
		t.Fatal(err)
	}
	defer l.Close()
	if _, err = l.Write([]byte("second\n")); err != nil {
		t.Fatal(err)
	}
	got, _ := os.ReadFile(filepath.Join(root, "logs", serviceLogName))
	if string(got) != "first\nsecond\n" {
		t.Fatalf("reopen did not append: %q", got)
	}
	if _, err = l.Write(bytes.Repeat([]byte("b"), 100)); err != nil {
		t.Fatal(err)
	}
	got, _ = os.ReadFile(filepath.Join(root, "logs", serviceLogName))
	if len(got) != 16 {
		t.Fatalf("oversized record not bounded: %d", len(got))
	}
}

func TestRotatingLogRejectsRelativeOrLinkedLocations(t *testing.T) {
	if _, err := openRotatingLog("relative", 16); err == nil {
		t.Fatal("relative data directory accepted")
	}
	root := t.TempDir()
	if err := os.Symlink(t.TempDir(), filepath.Join(root, "logs")); err != nil {
		t.Skip("symlinks unavailable")
	}
	if _, err := openRotatingLog(root, 16); err == nil {
		t.Fatal("linked log directory accepted")
	}
}
