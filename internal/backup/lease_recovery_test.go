package backup

import (
	"context"
	"encoding/json"
	"errors"
	"os"
	"strings"
	"testing"
	"time"

	"github.com/jonasthim/minecraft-server-ui/internal/domain"
	"github.com/jonasthim/minecraft-server-ui/internal/supervisor"
)

func insertLease(t *testing.T, s *Service, identity domain.ProcessIdentity, state string, expiry time.Time) string {
	t.Helper()
	raw, _ := json.Marshal(identity)
	id := strings.Repeat("b", 32)
	if _, err := s.db.Exec(`INSERT INTO backup_leases(id,instance_id,job_id,identity_json,expires_at,state,updated_at)VALUES(?,?,'original-job',?,?,?,?)`, id, identity.InstanceID, string(raw), expiry.UTC().Format(time.RFC3339Nano), state, stamp()); err != nil {
		t.Fatal(err)
	}
	return id
}
func leaseState(t *testing.T, s *Service, id string) string {
	t.Helper()
	var state string
	if err := s.db.QueryRow(`SELECT state FROM backup_leases WHERE id=?`, id).Scan(&state); err != nil {
		t.Fatal(err)
	}
	return state
}

func TestLeaseReleaseFailureJournalsOnlyProvenOutcome(t *testing.T) {
	for _, tc := range []struct{ proof, want string }{{"dead", "dead"}, {"replaced", "replaced"}, {"", "unresolved"}, {"released", "unresolved"}} {
		t.Run(tc.want+"/"+tc.proof, func(t *testing.T) {
			f := &leaseFixture{fail: "save-on"}
			states := []string{}
			journal := func(ctx context.Context, state string, expiry time.Time) error {
				states = append(states, state)
				return nil
			}
			probed := false
			gone := func(ctx context.Context) string {
				if ctx.Err() != nil {
					t.Fatal("proof ran on a canceled context")
				}
				probed = true
				return tc.proof
			}
			err := captureLease(t.Context(), f, f, domain.ProcessIdentity{InstanceID: "alpha"}, "lease", time.Minute, journal, gone, func(context.Context) error { return errors.New("JVM crashed during copy") })
			if err == nil {
				t.Fatal("crash hidden")
			}
			if !probed || f.steps[len(f.steps)-1] != "save-on" {
				t.Fatalf("save-on not attempted before proof: %v", f.steps)
			}
			if states[len(states)-1] != tc.want {
				t.Fatalf("journaled %v, want %s", states, tc.want)
			}
		})
	}
	f := &leaseFixture{}
	states := []string{}
	_ = captureLease(t.Context(), f, f, domain.ProcessIdentity{InstanceID: "alpha"}, "lease", time.Minute, func(_ context.Context, state string, _ time.Time) error { states = append(states, state); return nil }, func(context.Context) string { t.Fatal("proof consulted after verified release"); return "" }, func(context.Context) error { return nil })
	if states[len(states)-1] != "released" {
		t.Fatal(states)
	}
}

func TestCrashDuringLeaseAllowsStartAfterDeadProof(t *testing.T) {
	s, native, _ := fixture(t, true)
	lease := insertLease(t, s, native.identity, "unresolved", time.Now().Add(time.Minute))
	// The leased JVM still looks alive: saving may be off, so stay blocked.
	if err := s.CheckReady(t.Context(), "alpha"); err == nil {
		t.Fatal("possibly live save-off JVM admitted mutation")
	}
	if got := leaseState(t, s, lease); got != "unresolved" {
		t.Fatal(got)
	}
	native.mu.Lock()
	native.live = false
	native.mu.Unlock()
	if err := s.CheckReady(t.Context(), "alpha"); err != nil {
		t.Fatalf("dead leased JVM still blocks start: %v", err)
	}
	if got := leaseState(t, s, lease); got != "dead" {
		t.Fatal(got)
	}
}

type replacedLeaseNative struct {
	*testNative
	old     domain.ProcessIdentity
	oldLive bool
}

func (n replacedLeaseNative) Inspect(ctx context.Context, id domain.ProcessIdentity) (supervisor.Observation, error) {
	if id == n.old {
		if n.oldLive {
			return supervisor.Observation{State: domain.StateRunning, ProcessRunning: true}, nil
		}
		return supervisor.Observation{State: domain.StateStopped}, nil
	}
	return n.testNative.Inspect(ctx, id)
}

func TestCheckReadyClearsLeaseOfReplacedJVMOnly(t *testing.T) {
	for _, oldLive := range []bool{false, true} {
		s, native, _ := fixture(t, true)
		old := native.identity
		old.StartIdentity = "crashed"
		s.native = replacedLeaseNative{native, old, oldLive}
		lease := insertLease(t, s, old, "unresolved", time.Now().Add(time.Minute))
		err := s.CheckReady(t.Context(), "alpha")
		if oldLive {
			if err == nil || leaseState(t, s, lease) != "unresolved" {
				t.Fatal("still-live old JVM lease cleared")
			}
			continue
		}
		if err != nil {
			t.Fatalf("replaced JVM lease still blocks: %v", err)
		}
		if got := leaseState(t, s, lease); got != "replaced" {
			t.Fatal(got)
		}
	}
}

type uncertainLeaseNative struct {
	*testNative
	identityErr error
}

func (n uncertainLeaseNative) Identity(ctx context.Context, id string) (domain.ProcessIdentity, error) {
	if n.identityErr != nil {
		return domain.ProcessIdentity{}, n.identityErr
	}
	return n.testNative.Identity(ctx, id)
}
func (n uncertainLeaseNative) Inspect(context.Context, domain.ProcessIdentity) (supervisor.Observation, error) {
	return supervisor.Observation{State: domain.StateUnknown}, nil
}

func TestUncertainLeasedProcessStaysBlocked(t *testing.T) {
	for _, identityErr := range []error{nil, os.ErrNotExist, errors.New("native probe unavailable")} {
		s, native, _ := fixture(t, true)
		s.native = uncertainLeaseNative{native, identityErr}
		lease := insertLease(t, s, native.identity, "unresolved", time.Now().Add(-time.Second))
		if err := s.CheckReady(t.Context(), "alpha"); err == nil {
			t.Fatalf("uncertain process admitted (identity error %v)", identityErr)
		}
		if got := leaseState(t, s, lease); got != "unresolved" {
			t.Fatal(got)
		}
	}
}

func TestReconcileLeasesIsolatesPossiblyLiveInstance(t *testing.T) {
	s, native, _ := fixture(t, true)
	s.console = nil // no saving repair possible: the live lease stays uncertain
	lease := insertLease(t, s, native.identity, "unresolved", time.Now().Add(time.Minute))
	err := s.ReconcileLeases(t.Context())
	blocked, isolated := IsolatedLeaseBlock(err)
	if !isolated || len(blocked) != 1 || blocked[0] != "alpha" {
		t.Fatalf("live unresolved lease not isolated: %v", err)
	}
	var coded *domain.Error
	if !errors.As(err, &coded) || coded.Code != domain.CodeUnavailable {
		t.Fatalf("unresolved lease lost its unavailable code: %v", err)
	}
	if got := leaseState(t, s, lease); got != "unresolved" {
		t.Fatal(got)
	}
	if err = s.CheckReady(t.Context(), "alpha"); err == nil {
		t.Fatal("blocked instance admitted")
	}
	if err = s.CheckReady(t.Context(), "beta"); err != nil {
		t.Fatalf("unrelated instance blocked by another instance's lease: %v", err)
	}
	if _, err = s.db.Exec(`UPDATE backup_leases SET identity_json='{}' WHERE id=?`, lease); err != nil {
		t.Fatal(err)
	}
	if _, isolated = IsolatedLeaseBlock(s.ReconcileLeases(t.Context())); isolated {
		t.Fatal("corrupt lease journal treated as isolated instance block")
	}
}
