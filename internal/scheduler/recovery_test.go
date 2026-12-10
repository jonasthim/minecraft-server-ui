package scheduler

import (
	"context"
	"database/sql"
	"errors"
	"github.com/jonasthim/minecraft-server-ui/internal/domain"
	"github.com/jonasthim/minecraft-server-ui/internal/jobs"
	"github.com/jonasthim/minecraft-server-ui/internal/launcher"
	"github.com/jonasthim/minecraft-server-ui/internal/lifecycle"
	"github.com/jonasthim/minecraft-server-ui/internal/supervisor"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

type nativeFake struct {
	id          domain.ProcessIdentity
	observation supervisor.Observation
	err         error
	// failReads makes the next Identity calls fail like a briefly held file.
	failReads int
}

func (n *nativeFake) Identity(context.Context, string) (domain.ProcessIdentity, error) {
	if n.failReads > 0 {
		n.failReads--
		return domain.ProcessIdentity{}, errors.New("sharing violation")
	}
	return n.id, n.err
}
func (n *nativeFake) Inspect(context.Context, domain.ProcessIdentity) (supervisor.Observation, error) {
	return n.observation, n.err
}
func TestRecoveryOnlyExactUnexpectedExitAndDurableStop(t *testing.T) {
	database, s, now, _, _ := setup(t)
	if _, e := database.Exec(`UPDATE users SET role='admin' WHERE id=1`); e != nil {
		t.Fatal(e)
	}
	native := &nativeFake{id: domain.ProcessIdentity{InstanceID: "alpha", PID: 123, StartIdentity: "pid-generation-1", StartedAt: now.Add(-time.Hour)}}
	native.observation = supervisor.Observation{State: domain.StateRunning, ProcessRunning: true}
	s.config.Native = native
	user := domain.User{ID: 1, Role: domain.RoleAdmin}
	if _, e := s.ConfigureRecovery(t.Context(), "alpha", true, user); e != nil {
		t.Fatal(e)
	}
	if e := s.ObserveRecovery(t.Context()); e != nil {
		t.Fatal(e)
	}
	status, e := s.Recovery(t.Context(), "alpha")
	if e != nil || len(status.Attempts) != 0 {
		t.Fatal(status, e)
	}
	native.observation = supervisor.Observation{State: domain.StateCrashed} // no final proof
	if e = s.ObserveRecovery(t.Context()); e != nil {
		t.Fatal(e)
	}
	status, e = s.Recovery(t.Context(), "alpha")
	if e != nil || len(status.Attempts) != 0 {
		t.Fatal(status, e)
	}
	native.observation.Exit = &launcher.Exit{Identity: native.id, ExitedAt: *now, ExitCode: 1}
	if e = s.ObserveRecovery(t.Context()); e != nil {
		t.Fatal(e)
	}
	status, e = s.Recovery(t.Context(), "alpha")
	if e != nil || len(status.Attempts) != 1 || !status.Attempts[0].DueAt.Equal(now.Add(10*time.Second)) {
		t.Fatal(status, e)
	}
	fresh := New(Config{DB: database, Now: func() time.Time { return *now }, HostTimezone: "UTC", Native: native})
	if e = fresh.CancelRecovery(t.Context(), "alpha", user); e != nil {
		t.Fatal(e)
	}
	if e = fresh.ObserveRecovery(t.Context()); e != nil {
		t.Fatal(e)
	}
	status, e = fresh.Recovery(t.Context(), "alpha")
	if e != nil || len(status.Attempts) != 1 || status.Attempts[0].State != "cancelled" {
		t.Fatal(status, e)
	}
}
func TestCrashAdmissionRollingWindowBoundary(t *testing.T) {
	database, s, now, _, _ := setup(t)
	if _, e := database.Exec(`UPDATE users SET role='admin' WHERE id=1`); e != nil {
		t.Fatal(e)
	}
	// Configure before the attempts: the window never reaches back past the
	// latest administrator configuration.
	configured := *now
	*now = at("2026-10-16T11:40:00Z")
	if _, e := s.ConfigureRecovery(t.Context(), "alpha", true, domain.User{ID: 1, Role: domain.RoleAdmin}); e != nil {
		t.Fatal(e)
	}
	*now = configured
	for i, ts := range []string{"2026-10-16T11:50:00Z", "2026-10-16T11:55:00Z", "2026-10-16T11:59:00Z"} {
		_, e := database.Exec(`INSERT INTO crash_attempts(id,instance_id,epoch,actor_id,generation,identity_json,due_at,admitted_at,state) VALUES(?,'alpha',1,1,?,'{}',?,?,'admitted')`, string(rune('a'+i)), string(rune('a'+i)), stamp(at(ts)), stamp(at(ts)))
		if e != nil {
			t.Fatal(e)
		}
	}
	delay, allowed, e := s.retryDelay(t.Context(), "alpha", *now)
	if e != nil || allowed {
		t.Fatal(delay, allowed, e)
	}
	*now = now.Add(time.Nanosecond)
	delay, allowed, e = s.retryDelay(t.Context(), "alpha", *now)
	if e != nil || !allowed || delay != 60*time.Second {
		t.Fatal(delay, allowed, e)
	}
}
func TestRecoveryGuardRejectsStopAndChangedNativeGeneration(t *testing.T) {
	database, s, now, _, _ := setup(t)
	if _, e := database.Exec(`UPDATE users SET role='admin' WHERE id=1`); e != nil {
		t.Fatal(e)
	}
	native := &nativeFake{id: domain.ProcessIdentity{InstanceID: "alpha", PID: 123, StartIdentity: "one", StartedAt: now.Add(-time.Hour)}}
	native.observation = supervisor.Observation{ProcessRunning: true}
	s.config.Native = native
	user := domain.User{ID: 1, Role: domain.RoleAdmin}
	if _, e := s.ConfigureRecovery(t.Context(), "alpha", true, user); e != nil {
		t.Fatal(e)
	}
	native.observation = supervisor.Observation{State: domain.StateCrashed, Exit: &launcher.Exit{Identity: native.id, ExitedAt: *now, ExitCode: 1}}
	if e := s.ObserveRecovery(t.Context()); e != nil {
		t.Fatal(e)
	}
	status, _ := s.Recovery(t.Context(), "alpha")
	attempt := status.Attempts[0].ID
	*now = status.Attempts[0].DueAt
	starts := 0
	start := func() (domain.ProcessIdentity, error) { starts++; return native.id, nil }
	original := native.id
	native.id.StartIdentity = "manual-new-generation"
	if _, e := s.admitRecoveryStart(t.Context(), "alpha", attempt, start); e == nil || starts != 0 {
		t.Fatal(starts, e)
	}
	native.id = original
	if e := s.CancelRecovery(t.Context(), "alpha", user); e != nil {
		t.Fatal(e)
	}
	if _, e := s.admitRecoveryStart(t.Context(), "alpha", attempt, start); e == nil || starts != 0 {
		t.Fatal(starts, e)
	}
}
func TestRecoveryGuardPersistsAdmissionBeforeNativeIO(t *testing.T) {
	database, s, now, _, _ := setup(t)
	if _, e := database.Exec(`UPDATE users SET role='admin' WHERE id=1`); e != nil {
		t.Fatal(e)
	}
	native := &nativeFake{id: domain.ProcessIdentity{InstanceID: "alpha", PID: 123, StartIdentity: "one", StartedAt: now.Add(-time.Hour)}}
	s.config.Native = native
	if _, e := s.ConfigureRecovery(t.Context(), "alpha", true, domain.User{ID: 1, Role: domain.RoleAdmin}); e != nil {
		t.Fatal(e)
	}
	native.observation = supervisor.Observation{State: domain.StateCrashed, Exit: &launcher.Exit{Identity: native.id, ExitedAt: *now, ExitCode: 1}}
	if e := s.ObserveRecovery(t.Context()); e != nil {
		t.Fatal(e)
	}
	status, _ := s.Recovery(t.Context(), "alpha")
	attempt := status.Attempts[0].ID
	*now = status.Attempts[0].DueAt
	_, e := s.admitRecoveryStart(t.Context(), "alpha", attempt, func() (domain.ProcessIdentity, error) {
		var state, admitted string
		err := database.QueryRow(`SELECT state,admitted_at FROM crash_attempts WHERE id=?`, attempt).Scan(&state, &admitted)
		if err != nil || state != "admitted" || admitted == "" {
			t.Fatal(state, admitted, err)
		}
		return native.id, nil
	})
	if e != nil {
		t.Fatal(e)
	}
	if _, e = s.admitRecoveryStart(t.Context(), "alpha", attempt, func() (domain.ProcessIdentity, error) {
		t.Fatal("repeated consumed native start")
		return native.id, nil
	}); e == nil {
		t.Fatal("missing consumed-attempt error")
	}
}

type recoveryStartFake struct{ starts atomic.Int32 }

func (f *recoveryStartFake) StartForRecovery(ctx context.Context, e *jobs.Execution, actor domain.User, guard lifecycle.RecoveryStartGuard) error {
	return e.WithInstanceMutation(ctx, func(id string) error {
		_, err := guard(ctx, id, func() (domain.ProcessIdentity, error) {
			f.starts.Add(1)
			return domain.ProcessIdentity{}, errors.New("native launch failed")
		})
		return err
	})
}
func TestCrashRecoveryQueueAdmitsAtMostThreeWithIncreasingDelays(t *testing.T) {
	database, s, now, _, _ := setup(t)
	if _, e := database.Exec(`UPDATE users SET role='admin' WHERE id=1`); e != nil {
		t.Fatal(e)
	}
	native := &nativeFake{id: domain.ProcessIdentity{InstanceID: "alpha", PID: 123, StartIdentity: "one", StartedAt: now.Add(-time.Hour)}}
	native.observation = supervisor.Observation{State: domain.StateCrashed, Exit: &launcher.Exit{Identity: native.id, ExitedAt: *now, ExitCode: 1}}
	q := jobs.New(database, nil)
	defer q.Stop(context.Background())
	feature := &recoveryStartFake{}
	s.config.Native = native
	s.config.Jobs = q
	s.config.Lifecycle = feature
	if e := s.RegisterJobs(); e != nil {
		t.Fatal(e)
	}
	if e := q.Start(t.Context()); e != nil {
		t.Fatal(e)
	}
	if _, e := s.ConfigureRecovery(t.Context(), "alpha", true, domain.User{ID: 1, Role: domain.RoleAdmin}); e != nil {
		t.Fatal(e)
	}
	for _, delay := range []time.Duration{10 * time.Second, 30 * time.Second, 60 * time.Second} {
		before := *now
		if e := s.ObserveRecovery(t.Context()); e != nil {
			t.Fatal(e)
		}
		status, e := s.Recovery(t.Context(), "alpha")
		if e != nil || !status.Attempts[0].DueAt.Equal(before.Add(delay)) {
			t.Fatal(status, e, delay)
		}
		*now = status.Attempts[0].DueAt
		if e = s.dispatchRecovery(t.Context()); e != nil {
			t.Fatal(e)
		}
		var job string
		if e = database.QueryRow(`SELECT job_id FROM crash_attempts WHERE id=?`, status.Attempts[0].ID).Scan(&job); e != nil {
			t.Fatal(e)
		}
		deadline := time.Now().Add(time.Second)
		for {
			j, e := q.Get(t.Context(), job)
			if e != nil {
				t.Fatal(e)
			}
			if j.State == domain.JobFailed {
				break
			}
			if time.Now().After(deadline) {
				t.Fatal("retry did not finish", j)
			}
			time.Sleep(time.Millisecond)
		}
	}
	if e := s.ObserveRecovery(t.Context()); e != nil {
		t.Fatal(e)
	}
	if e := s.dispatchRecovery(t.Context()); e != nil {
		t.Fatal(e)
	}
	status, e := s.Recovery(t.Context(), "alpha")
	if e != nil || len(status.Attempts) != 3 || feature.starts.Load() != 3 {
		t.Fatal(status, e, feature.starts.Load())
	}
}
func TestCrashPublisherRecoversLostAcknowledgementByExactGeneration(t *testing.T) {
	database, s, now, _, _ := setup(t)
	native := &nativeFake{id: domain.ProcessIdentity{InstanceID: "alpha", PID: 123, StartIdentity: "one", StartedAt: now.Add(-time.Hour)}}
	native.observation = supervisor.Observation{State: domain.StateCrashed, Exit: &launcher.Exit{Identity: native.id, ExitedAt: *now, ExitCode: 1}}
	seen := map[string]int{}
	publish := func(_ context.Context, event CrashEvent) error {
		seen[event.ID]++
		if seen[event.ID] == 1 {
			return errors.New("publisher ack lost")
		}
		return nil
	}
	s.config.Native = native
	s.config.OnCrash = publish
	if e := s.ObserveRecovery(t.Context()); e == nil {
		t.Fatal("lost publisher ack not reported")
	}
	fresh := New(Config{DB: database, Native: native, Now: func() time.Time { return *now }, OnCrash: publish})
	if e := fresh.ObserveRecovery(t.Context()); e != nil {
		t.Fatal(e)
	}
	if e := fresh.ObserveRecovery(t.Context()); e != nil {
		t.Fatal(e)
	}
	if len(seen) != 1 {
		t.Fatal(seen)
	}
	for _, n := range seen {
		if n != 2 {
			t.Fatal(seen)
		}
	}
}

func TestDeliberateStopWithUncertainIdentitySuspendsRecovery(t *testing.T) {
	for _, uncertainty := range []string{"lookup_failure", "missing_native", "invalid_identity"} {
		t.Run(uncertainty, func(t *testing.T) {
			database, s, now, _, _ := setup(t)
			if _, err := database.Exec(`UPDATE users SET role='admin' WHERE id=1`); err != nil {
				t.Fatal(err)
			}
			original := domain.ProcessIdentity{InstanceID: "alpha", PID: 123, StartIdentity: "stopped-generation", StartedAt: now.Add(-time.Hour)}
			native := &nativeFake{id: original, observation: supervisor.Observation{State: domain.StateCrashed, Exit: &launcher.Exit{Identity: original, ExitedAt: *now, ExitCode: 1}}}
			s.config.Native = native
			admin := domain.User{ID: 1, Role: domain.RoleAdmin}
			if _, err := s.ConfigureRecovery(t.Context(), "alpha", true, admin); err != nil {
				t.Fatal(err)
			}
			if err := s.ObserveRecovery(t.Context()); err != nil {
				t.Fatal(err)
			}
			switch uncertainty {
			case "lookup_failure":
				native.err = errors.New("temporary identity failure")
			case "missing_native":
				s.config.Native = nil
			case "invalid_identity":
				native.id = domain.ProcessIdentity{InstanceID: "alpha"}
			}
			if err := s.CancelRecovery(t.Context(), "alpha", admin); err != nil {
				t.Fatal(err)
			}
			native.err = nil
			native.id = original
			fresh := New(Config{DB: database, Now: func() time.Time { return *now }, Native: native, HostTimezone: "UTC"})
			if err := fresh.ObserveRecovery(t.Context()); err != nil {
				t.Fatal(err)
			}
			status, err := fresh.Recovery(t.Context(), "alpha")
			if err != nil || status.Enabled || !strings.Contains(status.Reason, "re-enable") || len(status.Attempts) != 1 || status.Attempts[0].State != "cancelled" {
				t.Fatal("uncertain stop permitted old-generation recovery", status, err)
			}
			// Restoring observations, even for a new generation, does not silently lift
			// the persisted suspension. Re-enablement requires an administrator action.
			native.id.StartIdentity = "later-generation"
			native.observation.Exit.Identity = native.id
			if err = fresh.ObserveRecovery(t.Context()); err != nil {
				t.Fatal(err)
			}
			status, err = fresh.Recovery(t.Context(), "alpha")
			if err != nil || status.Enabled || len(status.Attempts) != 1 {
				t.Fatal(status, err)
			}
			if _, err = fresh.ConfigureRecovery(t.Context(), "alpha", true, domain.User{ID: 1, Role: domain.RoleOperator}); domain.AsError(err).Code != domain.CodeForbidden {
				t.Fatal(err)
			}
			if _, err = fresh.ConfigureRecovery(t.Context(), "alpha", true, admin); err != nil {
				t.Fatal(err)
			}
			if err = fresh.ObserveRecovery(t.Context()); err != nil {
				t.Fatal(err)
			}
			status, err = fresh.Recovery(t.Context(), "alpha")
			if err != nil || !status.Enabled || len(status.Attempts) != 2 {
				t.Fatal(status, err)
			}
		})
	}
}

func TestRecoveryGuardRetriesTransientNativeReadErrors(t *testing.T) {
	database, s, now, _, _ := setup(t)
	if _, e := database.Exec(`UPDATE users SET role='admin' WHERE id=1`); e != nil {
		t.Fatal(e)
	}
	native := &nativeFake{id: domain.ProcessIdentity{InstanceID: "alpha", PID: 123, StartIdentity: "one", StartedAt: now.Add(-time.Hour)}}
	s.config.Native = native
	if _, e := s.ConfigureRecovery(t.Context(), "alpha", true, domain.User{ID: 1, Role: domain.RoleAdmin}); e != nil {
		t.Fatal(e)
	}
	native.observation = supervisor.Observation{State: domain.StateCrashed, Exit: &launcher.Exit{Identity: native.id, ExitedAt: *now, ExitCode: 1}}
	if e := s.ObserveRecovery(t.Context()); e != nil {
		t.Fatal(e)
	}
	status, _ := s.Recovery(t.Context(), "alpha")
	*now = status.Attempts[0].DueAt
	native.failReads = 2
	started := false
	if _, e := s.admitRecoveryStart(t.Context(), "alpha", status.Attempts[0].ID, func() (domain.ProcessIdentity, error) {
		started = true
		return native.id, nil
	}); e != nil || !started {
		t.Fatalf("transient read blocked recovery: started=%v err=%v", started, e)
	}
}

// An in-game /stop (operator or plugin) exits 0 without a recorded stop
// reason. It is a clean stop: no retry, no crash event, and visible in state.
func TestUnrecordedCleanExitIsNotRecoveredOrNotified(t *testing.T) {
	database, s, now, _, _ := setup(t)
	if _, e := database.Exec(`UPDATE users SET role='admin' WHERE id=1`); e != nil {
		t.Fatal(e)
	}
	native := &nativeFake{id: domain.ProcessIdentity{InstanceID: "alpha", PID: 123, StartIdentity: "clean", StartedAt: now.Add(-time.Hour)}}
	native.observation = supervisor.Observation{State: domain.StateCrashed, Exit: &launcher.Exit{Identity: native.id, ExitedAt: *now, ExitCode: 0}}
	s.config.Native = native
	notified := 0
	s.config.OnCrash = func(context.Context, CrashEvent) error { notified++; return nil }
	if _, e := s.ConfigureRecovery(t.Context(), "alpha", true, domain.User{ID: 1, Role: domain.RoleAdmin}); e != nil {
		t.Fatal(e)
	}
	for range 2 {
		if e := s.ObserveRecovery(t.Context()); e != nil {
			t.Fatal(e)
		}
	}
	status, e := s.Recovery(t.Context(), "alpha")
	if e != nil || len(status.Attempts) != 0 || !status.Enabled || status.Reason != cleanStopReason {
		t.Fatal(status, e)
	}
	var events int
	if e = database.QueryRow(`SELECT count(*) FROM scheduler_crash_events`).Scan(&events); e != nil || events != 0 || notified != 0 {
		t.Fatal(events, notified, e)
	}
}

// Nonzero exits, signal deaths (Go reports -1 for a Unix signal; taskkill /F
// reports 1) and exit 0 with a fresh crash report remain crashes: retried and
// notified.
func TestUnrecordedNonzeroExitIsRecoveredAndNotified(t *testing.T) {
	for _, exit := range []launcher.Exit{{ExitCode: 1}, {ExitCode: -1}, {ExitCode: 137}, {ExitCode: 0, CrashReport: true}} {
		database, s, now, _, _ := setup(t)
		if _, e := database.Exec(`UPDATE users SET role='admin' WHERE id=1`); e != nil {
			t.Fatal(e)
		}
		native := &nativeFake{id: domain.ProcessIdentity{InstanceID: "alpha", PID: 123, StartIdentity: "crash", StartedAt: now.Add(-time.Hour)}}
		exit.Identity, exit.ExitedAt = native.id, *now
		native.observation = supervisor.Observation{State: domain.StateCrashed, Exit: &exit}
		s.config.Native = native
		notified := 0
		s.config.OnCrash = func(context.Context, CrashEvent) error { notified++; return nil }
		if _, e := s.ConfigureRecovery(t.Context(), "alpha", true, domain.User{ID: 1, Role: domain.RoleAdmin}); e != nil {
			t.Fatal(e)
		}
		if e := s.ObserveRecovery(t.Context()); e != nil {
			t.Fatal(e)
		}
		status, e := s.Recovery(t.Context(), "alpha")
		if e != nil || len(status.Attempts) != 1 || status.Attempts[0].State != "pending" || !status.Attempts[0].DueAt.Equal(now.Add(10*time.Second)) || notified != 1 {
			t.Fatal(exit, status, e, notified)
		}
	}
}

// After three admitted attempts in the window, a further crash disables
// recovery durably; only an administrator re-enable (which starts a fresh
// window) resumes it.
func TestCrashAfterThreeAttemptsDisablesUntilAdministratorReenables(t *testing.T) {
	database, s, now, _, _ := setup(t)
	if _, e := database.Exec(`UPDATE users SET role='admin' WHERE id=1`); e != nil {
		t.Fatal(e)
	}
	admin := domain.User{ID: 1, Role: domain.RoleAdmin}
	if _, e := s.ConfigureRecovery(t.Context(), "alpha", true, admin); e != nil {
		t.Fatal(e)
	}
	// Three attempts admitted (and completed) after configuration, inside the window.
	for i, offset := range []time.Duration{10 * time.Second, 50 * time.Second, 120 * time.Second} {
		ts := stamp(now.Add(offset))
		insertAdmittedAttempt(t, database, string(rune('a'+i)), ts, "succeeded")
	}
	*now = now.Add(3 * time.Minute)
	native := &nativeFake{id: domain.ProcessIdentity{InstanceID: "alpha", PID: 456, StartIdentity: "fourth", StartedAt: now.Add(-time.Minute)}}
	native.observation = supervisor.Observation{State: domain.StateCrashed, Exit: &launcher.Exit{Identity: native.id, ExitedAt: *now, ExitCode: 1}}
	s.config.Native = native
	for range 2 {
		if e := s.ObserveRecovery(t.Context()); e != nil {
			t.Fatal(e)
		}
	}
	status, e := s.Recovery(t.Context(), "alpha")
	if e != nil || status.Enabled || !strings.Contains(status.Reason, "Three restart attempts") || len(status.Attempts) != 3 {
		t.Fatal(status, e)
	}
	for _, a := range status.Attempts {
		if a.State != "admitted" {
			t.Fatal("unexpected queued attempt", status)
		}
	}
	// Later observations of the crashed generation stay disabled.
	*now = now.Add(time.Minute)
	if e = s.ObserveRecovery(t.Context()); e != nil {
		t.Fatal(e)
	}
	if status, e = s.Recovery(t.Context(), "alpha"); e != nil || status.Enabled || len(status.Attempts) != 3 {
		t.Fatal(status, e)
	}
	// Re-enable while the three attempts are still inside the old rolling
	// window: the administrator's configuration starts a fresh budget.
	if _, e = s.ConfigureRecovery(t.Context(), "alpha", true, admin); e != nil {
		t.Fatal(e)
	}
	if e = s.ObserveRecovery(t.Context()); e != nil {
		t.Fatal(e)
	}
	status, e = s.Recovery(t.Context(), "alpha")
	if e != nil || !status.Enabled || len(status.Attempts) != 4 || status.Attempts[0].State != "pending" || !status.Attempts[0].DueAt.Equal(now.Add(10*time.Second)) {
		t.Fatal(status, e)
	}
}

// A third attempt whose restart is still in flight (the crashed generation has
// not been replaced yet) is not a fourth crash and must not disable recovery.
func TestInFlightThirdAttemptDoesNotDisableRecovery(t *testing.T) {
	database, s, now, _, _ := setup(t)
	if _, e := database.Exec(`UPDATE users SET role='admin' WHERE id=1`); e != nil {
		t.Fatal(e)
	}
	if _, e := s.ConfigureRecovery(t.Context(), "alpha", true, domain.User{ID: 1, Role: domain.RoleAdmin}); e != nil {
		t.Fatal(e)
	}
	for i, offset := range []time.Duration{10 * time.Second, 50 * time.Second, 120 * time.Second} {
		// The last attempt's restart job is still running.
		state := "succeeded"
		if i == 2 {
			state = "running"
		}
		insertAdmittedAttempt(t, database, string(rune('a'+i)), stamp(now.Add(offset)), state)
	}
	*now = now.Add(3 * time.Minute)
	native := &nativeFake{id: domain.ProcessIdentity{InstanceID: "alpha", PID: 456, StartIdentity: "third", StartedAt: now.Add(-time.Minute)}}
	native.observation = supervisor.Observation{State: domain.StateCrashed, Exit: &launcher.Exit{Identity: native.id, ExitedAt: *now, ExitCode: 1}}
	s.config.Native = native
	if e := s.ObserveRecovery(t.Context()); e != nil {
		t.Fatal(e)
	}
	status, e := s.Recovery(t.Context(), "alpha")
	if e != nil || !status.Enabled || len(status.Attempts) != 3 {
		t.Fatal(status, e)
	}
}

func insertAdmittedAttempt(t *testing.T, database *sql.DB, id, ts, jobState string) {
	t.Helper()
	if _, e := database.Exec(`INSERT INTO jobs(id,instance_id,kind,state,created_at) VALUES(?,'alpha','crash_recovery',?,?)`, "job-"+id, jobState, ts); e != nil {
		t.Fatal(e)
	}
	if _, e := database.Exec(`INSERT INTO crash_attempts(id,instance_id,epoch,actor_id,generation,identity_json,due_at,admitted_at,state,job_id) VALUES(?,'alpha',1,1,?,'{}',?,?,'admitted',?)`, id, id, ts, ts, "job-"+id); e != nil {
		t.Fatal(e)
	}
}
