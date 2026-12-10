package backup

import (
	"context"
	"encoding/json"
	"errors"
	"log/slog"
	"os"
	"slices"
	"strings"
	"time"

	"github.com/jonasthim/minecraft-server-ui/internal/domain"
)

// UnresolvedLeasesError reports leases whose JVM may still be alive with saving
// disabled. Each listed instance stays blocked by CheckReady; other instances
// are unaffected. The launcher watchdog independently reissues save-on at the
// original lease expiry.
type UnresolvedLeasesError struct{ Instances []string }

func (e *UnresolvedLeasesError) Error() string {
	return "abandoned save lease requires saving recovery before new work (instances: " + strings.Join(e.Instances, ", ") + ")"
}
func (e *UnresolvedLeasesError) Unwrap() error {
	return domain.E(domain.CodeUnavailable, "abandoned save lease requires saving recovery before new work")
}

// IsolatedLeaseBlock reports whether err consists solely of per-instance
// unresolved leases. Any joined database, corruption or write failure is not
// isolated and must still fail startup.
func IsolatedLeaseBlock(err error) ([]string, bool) {
	u, ok := err.(*UnresolvedLeasesError)
	if !ok || u == nil {
		return nil, false
	}
	return slices.Clone(u.Instances), true
}

type leaseRow struct{ id, instance, raw, expiry string }

func (s *Service) leaseRows(ctx context.Context, instance string) ([]leaseRow, error) {
	query := `SELECT id,instance_id,identity_json,expires_at FROM backup_leases WHERE state IN ('armed','unresolved')`
	args := []any{}
	if instance != "" {
		query += ` AND instance_id=?`
		args = append(args, instance)
	}
	rows, err := s.db.QueryContext(ctx, query+` ORDER BY expires_at,id`, args...)
	if err != nil {
		return nil, err
	}
	entries := []leaseRow{}
	for rows.Next() {
		var e leaseRow
		if err = rows.Scan(&e.id, &e.instance, &e.raw, &e.expiry); err != nil {
			rows.Close()
			return nil, err
		}
		entries = append(entries, e)
	}
	return entries, errors.Join(rows.Err(), rows.Close())
}

func (e leaseRow) decode() (domain.ProcessIdentity, time.Time, error) {
	var identity domain.ProcessIdentity
	expiry, parseErr := time.Parse(time.RFC3339Nano, e.expiry)
	if json.Unmarshal([]byte(e.raw), &identity) != nil || identity.InstanceID != e.instance || !validKey(e.id) || parseErr != nil {
		return identity, expiry, errCorrupt
	}
	return identity, expiry, nil
}

// leaseProcessGone returns "dead" or "replaced" only when native inspection of
// the exact persisted JVM identity proves it is no longer running. Any probe
// failure or unknown state returns "" so the lease stays blocking.
func (s *Service) leaseProcessGone(ctx context.Context, identity domain.ProcessIdentity) (state string, liveSame bool) {
	if s.native == nil {
		return "", false
	}
	current, identityErr := s.native.Identity(ctx, identity.InstanceID)
	if identityErr != nil && !os.IsNotExist(identityErr) {
		return "", false
	}
	// Inspect the persisted old identity before classifying: an unverifiable
	// still-live old JVM must retain the saving repair warning.
	observed, inspectErr := s.native.Inspect(ctx, identity)
	if inspectErr != nil || observed.State == domain.StateUnknown {
		return "", false
	}
	if observed.ProcessRunning {
		return "", identityErr == nil && current == identity
	}
	if identityErr == nil && current != identity {
		return "replaced", false
	}
	return "dead", false
}

// ReconcileLeases must run before other recovery, HTTP, autostart and Resume.
// It attempts every outstanding lease even if one repair fails. Dead/replaced
// JVMs are distinct outcomes; they never receive a save-on for a recycled PID.
// When the only remaining problem is leases on possibly-live JVMs it returns
// *UnresolvedLeasesError so callers can isolate the affected instances.
func (s *Service) ReconcileLeases(ctx context.Context) error {
	entries, err := s.leaseRows(ctx, "")
	if err != nil {
		return err
	}
	var all error
	blocked := []string{}
	for _, e := range entries {
		identity, expiry, decodeErr := e.decode()
		if decodeErr != nil {
			all = errors.Join(all, decodeErr)
			continue
		}
		state, liveSame := s.leaseProcessGone(ctx, identity)
		if state == "" {
			state = "unresolved"
			if liveSame && s.console != nil {
				cleanup, cancel := context.WithTimeout(context.Background(), 30*time.Second)
				result, repairErr := s.console.RecoverSaving(cleanup, identity, e.id)
				cancel()
				if result.Verified && (repairErr == nil || !time.Now().Before(expiry)) {
					state = "released"
				}
			}
		}
		_, writeErr := s.db.ExecContext(ctx, `UPDATE backup_leases SET state=?,updated_at=? WHERE id=?`, state, stamp(), e.id)
		all = errors.Join(all, writeErr)
		if state == "unresolved" && !slices.Contains(blocked, e.instance) {
			blocked = append(blocked, e.instance)
		}
	}
	if len(blocked) == 0 {
		return all
	}
	unresolved := &UnresolvedLeasesError{Instances: blocked}
	if all == nil {
		return unresolved
	}
	return errors.Join(all, unresolved)
}

// settleInstanceLeases reclassifies one instance's outstanding leases whose
// exact leased JVM is provably dead or replaced. It never sends console
// commands: a possibly-live JVM keeps its lease blocking.
func (s *Service) settleInstanceLeases(ctx context.Context, id string) error {
	if s.native == nil {
		return nil
	}
	entries, err := s.leaseRows(ctx, id)
	if err != nil {
		return err
	}
	for _, e := range entries {
		identity, _, decodeErr := e.decode()
		if decodeErr != nil {
			continue
		}
		state, _ := s.leaseProcessGone(ctx, identity)
		if state == "" {
			continue
		}
		if _, err = s.db.ExecContext(ctx, `UPDATE backup_leases SET state=?,updated_at=? WHERE id=? AND state IN ('armed','unresolved')`, state, stamp(), e.id); err != nil {
			return err
		}
		slog.InfoContext(ctx, "save lease cleared: leased JVM no longer running", "instance_id", id, "lease_id", e.id, "outcome", state)
	}
	return nil
}

func (s *Service) Reconcile(ctx context.Context) error {
	leaseErr := s.ReconcileLeases(ctx)
	if leaseErr != nil {
		return leaseErr
	}
	return s.ReconcileRestores(ctx)
}
