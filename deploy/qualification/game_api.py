#!/usr/bin/env python3
"""Hosted-only shipping API + real protocol client acceptance.

No product state is written by this program except through HTTP/gameplay. Native
identity/runtime/lease records are read narrowly as corroborating evidence. Raw
HTTP, logs, archives, subprocess output and credentials never enter reports.
"""
import argparse
import datetime
import gzip
import hashlib
import http.cookiejar
import io
import json
import math
import os
from pathlib import Path, PurePosixPath
import queue
import re
import secrets
import sqlite3
import stat
import struct
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request
import uuid
import zipfile
from dataclasses import dataclass
from types import MappingProxyType

from manager_api import control, ready

BASE = "http://127.0.0.1:8080"
INSTANCE = "game-acceptance"
PREFIX = "/api/v1/instances/" + INSTANCE
YAW_A, YAW_B = 31.25, 121.25
DATA = Path(r"C:\ProgramData\MinecraftUI" if os.name == "nt" else "/var/lib/minecraft-ui")
HERE = Path(__file__).resolve().parent
IDENTIFIER = re.compile(r"^[a-zA-Z0-9_-]{1,64}$")
SHA256 = re.compile(r"^[a-f0-9]{64}$")
@dataclass(frozen=True)
class QualificationTuple:
    minecraft_version: str
    java_major: int
    scope: str
    protocol_capabilities: object
    simulation_distance: object
    flavor: str = "vanilla"
    loader_version: str = ""
    # False only when no supported protocol client exists for the version;
    # gameplay markers are then replaced by restored-file hash evidence.
    client: bool = True
    # Paper streams chunks without vanilla chunk-batch packets (observed on
    # 1.21.10/1.21.11); batches are then acknowledged if sent but not required.
    chunk_batches_optional: bool = False

    def selection(self):
        value = {"flavor": self.flavor, "minecraft_version": self.minecraft_version}
        if self.loader_version:
            value["loader_version"] = self.loader_version
        return value


# Vanilla tuple IDs are the version; loader tuples pin an exact upstream
# loader/build chosen from official metadata (stable/recommended where offered).
# Paper uses 1.21.10 (protocol 773, as vanilla 1.21.9): 1.21.9 has no stable
# Paper build and the headless client's 1.21.11 data is not yet qualified.
TUPLES = MappingProxyType({
    "1.12.2": QualificationTuple("1.12.2", 8, "vanilla-1.12.2-real-headless-game",
                                  MappingProxyType({"player_loaded": False, "chunk_batch": False, "tick_end": False}), None),
    "1.16.5": QualificationTuple("1.16.5", 8, "vanilla-1.16.5-real-headless-game",
                                  MappingProxyType({"player_loaded": False, "chunk_batch": False, "tick_end": False}), None),
    "1.18.2": QualificationTuple("1.18.2", 17, "vanilla-1.18.2-real-headless-game",
                                  MappingProxyType({"player_loaded": False, "chunk_batch": False, "tick_end": False}), 2),
    "1.20.5": QualificationTuple("1.20.5", 21, "vanilla-1.20.5-real-headless-game",
                                  MappingProxyType({"player_loaded": False, "chunk_batch": True, "tick_end": False}), 2),
    "1.21.9": QualificationTuple("1.21.9", 21, "vanilla-1.21.9-real-headless-game",
                                  MappingProxyType({"player_loaded": True, "chunk_batch": True, "tick_end": True}), 2),
    "26.3": QualificationTuple("26.3", 25, "vanilla-26.3-server-only-game",
                                  MappingProxyType({"player_loaded": True, "chunk_batch": True, "tick_end": True}), 2, client=False),
    "26.1": QualificationTuple("26.1", 25, "vanilla-26.1-real-headless-game",
                                  MappingProxyType({"player_loaded": True, "chunk_batch": True, "tick_end": True}), 2),
    "paper-1.21.10": QualificationTuple("1.21.10", 21, "paper-1.21.10-real-headless-game",
                                  MappingProxyType({"player_loaded": True, "chunk_batch": True, "tick_end": True}), 2, "paper", "130", chunk_batches_optional=True),
    "fabric-1.21.9": QualificationTuple("1.21.9", 21, "fabric-1.21.9-real-headless-game",
                                  MappingProxyType({"player_loaded": True, "chunk_batch": True, "tick_end": True}), 2, "fabric", "0.20.1"),
    "forge-1.20.1": QualificationTuple("1.20.1", 17, "forge-1.20.1-real-headless-game",
                                  MappingProxyType({"player_loaded": False, "chunk_batch": False, "tick_end": False}), 2, "forge", "47.4.28"),
    "forge-1.12.2": QualificationTuple("1.12.2", 8, "forge-1.12.2-real-headless-game",
                                  MappingProxyType({"player_loaded": False, "chunk_batch": False, "tick_end": False}), None, "forge", "14.23.5.2859"),
    "neoforge-1.21.1": QualificationTuple("1.21.1", 21, "neoforge-1.21.1-real-headless-game",
                                  MappingProxyType({"player_loaded": False, "chunk_batch": True, "tick_end": False}), 2, "neoforge", "21.1.266"),
})
PROCESS_START_ID = re.compile(
    r"^(?:[a-fA-F0-9]{8}(?:-[a-fA-F0-9]{4}){3}-[a-fA-F0-9]{12}:[0-9]{1,20}|"
    r"\{[a-fA-F0-9]{8}(?:-[a-fA-F0-9]{4}){3}-[a-fA-F0-9]{12}\}:[a-fA-F0-9]{16})$"
)
PERMISSION_PATHS = (
    "/", "/usr", "/usr/local", "/usr/local/bin", "/usr/local/bin/minecraft-ui",
    "/usr/local/lib", "/usr/local/lib/minecraft-ui", "/usr/local/lib/minecraft-ui/unitctl",
    "/etc", "/etc/systemd", "/etc/systemd/system", "/etc/systemd/system/minecraft@.service",
)


CREDENTIAL_HINT = re.compile(r"(?i)(passw|secret|token|bearer|api[-_ ]?key|authorization|cookie)")
AUTHORED_MESSAGE = re.compile(r"[A-Za-z][A-Za-z ,;.()'-]{0,199}")


class Failure(Exception):
    def __init__(self, code, **evidence):
        super().__init__(code)
        self.code = code
        self.evidence = evidence


def tuple_for(minecraft_version):
    value = TUPLES.get(minecraft_version) if isinstance(minecraft_version, str) else None
    require(value is not None, "tuple_not_allowlisted")
    return value


def require(condition, code):
    if not condition:
        raise Failure(code)


def parse_time(value):
    """RFC 3339 from Go (up to 9 fractional digits, Z) on Python 3.10+, whose
    fromisoformat accepts neither before 3.11."""
    match = re.fullmatch(r"(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d)(?:\.(\d{1,9}))?(Z|[+-]\d\d:\d\d)", value) if isinstance(value, str) else None
    if match is None:
        raise ValueError("timestamp malformed")
    fraction = (match.group(2) or "").ljust(6, "0")[:6]
    zone = "+00:00" if match.group(3) == "Z" else match.group(3)
    return datetime.datetime.fromisoformat(match.group(1) + "." + fraction + zone)


def hosted():
    require(os.environ.get("GITHUB_ACTIONS") == "true" and
            os.environ.get("RUNNER_ENVIRONMENT") == "github-hosted", "hosted_only")


def permission_snapshot(phase):
    require(phase in {"before-prefix-provisioning", "after-prefix-provisioning", "before-cleanup", "after-prefix-restoration"}, "permission_phase")
    records = []
    for path in PERMISSION_PATHS:
        record = {"path": path}
        try:
            info = os.lstat(path)
            record.update(exists=True, uid=info.st_uid, gid=info.st_gid, mode=format(stat.S_IMODE(info.st_mode), "o"),
                          device=info.st_dev, inode=info.st_ino, directory=stat.S_ISDIR(info.st_mode),
                          regular=stat.S_ISREG(info.st_mode), symlink=stat.S_ISLNK(info.st_mode))
        except FileNotFoundError:
            record["exists"] = False
        except OSError:
            record["metadata_read_failed"] = True
        records.append(record)
    return {"phase": phase, "paths": records}


def safe_directory(value):
    path = Path(value)
    require(path.is_absolute() and path.is_dir(), "output_directory")
    require(all(not p.is_symlink() for p in (path, *path.parents)), "output_symlink")
    for entry in path.iterdir():
        require(entry.name in {"commit.txt", "go-version.txt", "runner.txt"} and
                entry.is_file() and not entry.is_symlink() and entry.stat().st_size <= 4096, "output_not_empty")
    return path


def safe_id(value):
    require(isinstance(value, str) and IDENTIFIER.fullmatch(value), "response_identifier_invalid")
    return value


def api_operation(path, payload):
    method = "GET" if payload is None else "POST"
    fixed = {
        ("GET", "/api/v1/auth/status"): "auth_status", ("POST", "/api/v1/auth/setup"): "auth_setup",
        ("GET", "/api/v1/auth/me"): "auth_me", ("POST", "/api/v1/instances"): "instance_create",
        ("GET", PREFIX): "instance_detail", ("GET", PREFIX + "/lifecycle"): "lifecycle_state",
        ("POST", PREFIX + "/lifecycle/preview"): "lifecycle_preview", ("POST", PREFIX + "/lifecycle"): "lifecycle_mutation",
        ("GET", PREFIX + "/backups"): "backup_list", ("POST", PREFIX + "/backups"): "backup_create",
        ("GET", PREFIX + "/console/status"): "console_status",
    }
    if (method, path) in fixed:
        return fixed[(method, path)]
    if method == "GET" and re.fullmatch(re.escape(PREFIX) + r"/console/logs\?after=[0-9]+&limit=500", path):
        return "console_logs"
    if re.fullmatch(re.escape(PREFIX) + r"/backups/[a-f0-9]{32}/restore", path) and method == "POST":
        return "backup_restore"
    if re.fullmatch(re.escape(PREFIX) + r"/backups/[a-f0-9]{32}/download", path) and method == "GET":
        return "backup_download"
    if re.fullmatch(r"/api/v1/jobs/[a-zA-Z0-9_-]{1,64}", path) and method == "GET":
        return "job_state"
    if re.fullmatch(r"/api/v1/jobs/[a-zA-Z0-9_-]{1,64}/logs\?after=0&limit=500", path) and method == "GET":
        return "job_logs"
    return "unclassified"


def digest(path):
    value = hashlib.sha256()
    with open(path, "rb") as stream:
        for chunk in iter(lambda: stream.read(1 << 20), b""):
            value.update(chunk)
    return value.hexdigest()


def bounded_json(path, limit=1 << 20):
    require(path.is_file() and not path.is_symlink() and path.stat().st_size <= limit,
            "private_evidence_file_invalid")
    return json.loads(path.read_bytes())


def _read_bounded_launcher_json(path, limit=32768):
    """Read at most limit+1 bytes from one ordinary fixed launcher state file."""
    before = os.lstat(path)
    if stat.S_ISLNK(before.st_mode) or not stat.S_ISREG(before.st_mode) or before.st_size > limit:
        raise ValueError("launcher file is not a bounded ordinary file")
    flags = os.O_RDONLY | getattr(os, "O_BINARY", 0) | getattr(os, "O_NOFOLLOW", 0)
    fd = os.open(path, flags)
    with os.fdopen(fd, "rb") as stream:
        opened = os.fstat(stream.fileno())
        if not stat.S_ISREG(opened.st_mode) or not os.path.samestat(before, opened):
            raise ValueError("launcher file binding changed")
        raw = stream.read(limit + 1)
        after = os.fstat(stream.fileno())
    current = os.lstat(path)
    if len(raw) > limit or not os.path.samestat(opened, after) or not os.path.samestat(after, current) or \
       opened.st_size != after.st_size or opened.st_mtime_ns != after.st_mtime_ns:
        raise ValueError("launcher file changed while reading")
    return json.loads(raw)


def _valid_process_identity(value):
    if not isinstance(value, dict):
        return False
    if value.get("instance_id") != INSTANCE or not isinstance(value.get("instance_id"), str):
        return False
    if type(value.get("pid")) is not int or value["pid"] <= 0:
        return False
    if "launcher_pid" in value and (type(value["launcher_pid"]) is not int or value["launcher_pid"] <= 0):
        return False
    if not isinstance(value.get("start_identity"), str) or not PROCESS_START_ID.fullmatch(value["start_identity"]):
        return False
    for field in ("executable", "working_dir", "java_runtime_id"):
        if not isinstance(value.get(field), str) or not value[field]:
            return False
    checksum = value.get("java_checksum")
    if not isinstance(checksum, dict) or checksum.get("algorithm") != "sha256" or \
       not isinstance(checksum.get("value"), str) or not SHA256.fullmatch(checksum["value"]):
        return False
    started = value.get("started_at")
    if not isinstance(started, str):
        return False
    try:
        parsed = parse_time(started)
    except ValueError:
        return False
    return parsed.year > 1 or parsed.month > 1 or parsed.day > 1 or parsed.hour > 0 or parsed.minute > 0 or parsed.second > 0 or parsed.microsecond > 0


def _timestamp_present(value):
    if not isinstance(value, str):
        raise ValueError("timestamp missing or malformed")
    try:
        parsed = parse_time(value)
    except ValueError as error:
        raise ValueError("timestamp malformed") from error
    return parsed.year > 1 or parsed.month > 1 or parsed.day > 1 or parsed.hour > 0 or parsed.minute > 0 or parsed.second > 0 or parsed.microsecond > 0


def _watchdog_codes(value):
    if value == "":
        return []
    if not isinstance(value, str):
        raise ValueError("watchdog field malformed")
    categories = {"stop delivery failed": "stop_delivery_failed",
                  "persist stop intention failed": "stop_intention_persist_failed",
                  "forced termination failed": "forced_termination_failed"}
    parts = value.split("; ")
    if any(part not in categories for part in parts):
        return ["unclassified"]
    return sorted({categories[part] for part in parts})


def launcher_diagnostics():
    """Read only bounded launcher state below the accepted instance."""
    unavailable = {"diagnostic_available": False, "reason_code": "unavailable"}
    try:
        for directory in (DATA, DATA / "instances", DATA / "instances" / INSTANCE,
                          DATA / "instances" / INSTANCE / "state"):
            info = os.lstat(directory)
            if stat.S_ISLNK(info.st_mode) or not stat.S_ISDIR(info.st_mode):
                return {**unavailable, "reason_code": "unsafe_path"}
        state = DATA / "instances" / INSTANCE / "state"
        identity = _read_bounded_launcher_json(state / "identity.json")
        stop = _read_bounded_launcher_json(state / "stop.json")
        if not isinstance(identity, dict) or not _valid_process_identity(identity):
            return {**unavailable, "reason_code": "identity_malformed"}
        if not isinstance(stop, dict) or not _valid_process_identity(stop.get("identity")):
            return {**unavailable, "reason_code": "identity_malformed"}
        for record in (stop,):
            if type(record.get("deliberate")) is not bool or type(record.get("forced")) is not bool:
                return {**unavailable, "reason_code": "state_malformed"}
        if not isinstance(stop.get("identity"), dict):
            return {**unavailable, "reason_code": "identity_malformed"}
        exit_path = state / "exit.json"
        exit_present = os.path.lexists(exit_path)
        exit_record = None
        if exit_present:
            exit_record = _read_bounded_launcher_json(exit_path)
            if not isinstance(exit_record, dict) or not _valid_process_identity(exit_record.get("identity")):
                return {**unavailable, "reason_code": "identity_malformed"}
            if type(exit_record.get("deliberate")) is not bool or type(exit_record.get("forced")) is not bool:
                return {**unavailable, "reason_code": "state_malformed"}
        identity_match = identity == stop["identity"] and (exit_record is None or identity == exit_record["identity"])
        records = (stop,) if exit_record is None else (stop, exit_record)
        watchdog_diagnostics = sorted({code for record in records for code in _watchdog_codes(record.get("watchdog_error", ""))})
        stop_reason = stop.get("reason", "")
        if not isinstance(stop_reason, str):
            return {**unavailable, "reason_code": "state_malformed"}
        reason = stop_reason
        if exit_record is not None:
            exit_reason = exit_record.get("reason", "")
            if not isinstance(exit_reason, str):
                return {**unavailable, "reason_code": "exit_malformed"}
            if exit_reason:
                reason = exit_reason
        if type(stop.get("exit_code")) is not int or not -(1 << 31) <= stop["exit_code"] < (1 << 31):
            return {**unavailable, "reason_code": "state_malformed"}
        _timestamp_present(stop.get("exited_at"))
        exited_at_present = False
        exit_code = None
        if exit_record is not None:
            if type(exit_record.get("exit_code")) is not int or not -(1 << 31) <= exit_record["exit_code"] < (1 << 31):
                return {**unavailable, "reason_code": "exit_malformed"}
            exit_code = exit_record["exit_code"]
            exited_at_present = _timestamp_present(exit_record.get("exited_at"))
        reason_codes = {"operator": "operator", "manager_eof": "manager_eof",
                        "launcher_shutdown": "launcher_shutdown", "control_failed": "control_failed"}
        return {"diagnostic_available": True, "identity_match": identity_match,
                "exit_present": exit_present, "exited_at_present": exited_at_present,
                "deliberate": stop["deliberate"] or (exit_record is not None and exit_record["deliberate"]),
                "forced": stop["forced"] or (exit_record is not None and exit_record["forced"]),
                "watchdog_present": bool(watchdog_diagnostics), "watchdog_diagnostics": watchdog_diagnostics,
                "exit_code": exit_code, "reason_code": reason_codes.get(reason, "unclassified")}
    except Exception:
        # Diagnostics cannot replace or mask the primary failed lifecycle job.
        return {**unavailable, "reason_code": "state_unavailable"}


class API:
    def __init__(self):
        self.jar = http.cookiejar.CookieJar()
        self.client = urllib.request.build_opener(urllib.request.ProxyHandler({}), NoRedirect(),
                         urllib.request.HTTPCookieProcessor(self.jar))
        self.csrf = None

    def open(self, path, payload=None, expected=200, timeout=30, method=None):
        require(path.startswith("/api/v1/") and not any(c in path for c in "\r\n\\"), "api_path_invalid")
        headers = {"Content-Type": "application/json", "Origin": BASE}
        if self.csrf:
            headers["X-CSRF-Token"] = self.csrf
        request = urllib.request.Request(BASE + path, headers=headers, method=method,
                       data=None if payload is None else json.dumps(payload).encode())
        try:
            response = self.client.open(request, timeout=timeout)
        except urllib.error.HTTPError as error:
            response = error
        if response.status != expected:
            status = response.status
            # Parse only the public enum. Never report server messages/details.
            code = "unclassified"
            try:
                body = json.loads(response.read(65536))
                candidate = body.get("error", {}).get("code")
                if candidate in {"validation_failed", "unsupported", "unavailable", "conflict", "instance_busy", "forbidden", "not_found", "unauthenticated", "port_in_use", "internal"}:
                    code = candidate
            except (ValueError, AttributeError, TypeError):
                pass
            finally:
                response.close()
            raise Failure("api_http_status", http_status=status, api_code=code, api_operation=api_operation(path, payload))
        return response

    def request(self, path, payload=None, expected=200, timeout=30, method=None):
        with self.open(path, payload, expected, timeout, method) as response:
            require(response.headers.get_content_type() == "application/json", "api_not_json")
            raw = response.read((2 << 20) + 1)
            require(len(raw) <= 2 << 20, "api_body_bound")
            return json.loads(raw)

    def job(self, response, timeout=900):
        job = response["job"]
        identifier = safe_id(job["id"])
        until = time.monotonic() + timeout
        while time.monotonic() < until:
            job = self.request("/api/v1/jobs/" + identifier)["job"]
            state = job.get("state")
            if state in {"succeeded", "failed", "cancelled"}:
                phase = job.get("phase", "unknown")
                phase = phase if isinstance(phase, str) and re.fullmatch(r"[a-z_]{1,64}", phase) else "unclassified"
                if state != "succeeded":
                    evidence = {"job_state": state, "job_phase": phase,
                                "job_diagnostics": self.job_diagnostics(identifier),
                                "console_diagnostics": self.console_diagnostics()}
                    if phase == "verifying_backup":
                        evidence["world_diagnostics"] = self.world_diagnostics()
                    if phase == "stopping_process":
                        evidence["launcher_diagnostics"] = launcher_diagnostics()
                    raise Failure("job_terminal_failure", **evidence)
                return job
            time.sleep(1)
        phase = job.get("phase", "unknown") if isinstance(job, dict) else "unknown"
        phase = phase if isinstance(phase, str) and re.fullmatch(r"[a-z_]{1,64}", phase) else "unclassified"
        raise Failure("job_timeout", job_phase=phase, job_diagnostics=self.job_diagnostics(identifier),
                      console_diagnostics=self.console_diagnostics())

    def job_diagnostics(self, identifier):
        # Job.error is intentionally generic. Classify only exact authored
        # public lifecycle messages from one bounded page; never emit its text,
        # wrapped causes, arbitrary paths/URLs, or raw job output.
        messages = {
            "Lifecycle operation failed; inspect its phase and current process state before retrying.": "lifecycle_failure_unspecified",
            "install preview expired or instance changed; resolve again": "install_preview_stale",
            "original selection changed since preview": "install_selection_changed",
            "install preview no longer matches the exact instance selection": "install_selection_mismatch",
            "preview Java selection changed": "install_java_selection_changed",
            "managed distribution/runtime service unavailable": "managed_services_unavailable",
            "current-job lifecycle verification is unavailable": "job_lifecycle_verification_unavailable",
            "instance unit state is unknown": "native_unit_state_unknown",
            "instance unit is active": "native_unit_active",
            "Lifecycle activation recovery failed; inspect job phase and current process state before retrying.": "activation_recovery_failed",
            "Lifecycle managed java verification failed; inspect job phase and current process state before retrying.": "managed_java_verification_failed",
            "Lifecycle materialization failed; inspect job phase and current process state before retrying.": "materialization_failed",
            "Lifecycle verified distribution install failed; inspect job phase and current process state before retrying.": "verified_distribution_install_failed",
            "Lifecycle activation failed; inspect job phase and current process state before retrying.": "activation_failed",
            "Lifecycle process identity failed; inspect job phase and current process state before retrying.": "process_identity_failed",
            "Native stop did not complete cleanly; inspect current process state and launcher recovery details.": "native_stop_unclean",
            "Native stop OS error: unavailable.": "stop_native_os_error_unavailable",
            "Native stop process API: open_process.": "stop_process_api_open_process",
            "Native stop process API: wait_process.": "stop_process_api_wait_process",
            "Native stop process API: get_process_times.": "stop_process_api_get_process_times",
            "Native stop process API: query_image.": "stop_process_api_query_image",
            "Native stop process API: boot_identity.": "stop_process_api_boot_identity",
            "Native stop diagnostic: lock_wait_failed.": "stop_lock_wait_failed",
            "Native stop diagnostic: initial_probe_failed.": "stop_initial_probe_failed",
            "Native stop diagnostic: process_probe_failed.": "stop_process_probe_failed",
            "Native stop diagnostic: process_wait_timeout.": "stop_process_wait_timeout",
            "Native stop diagnostic: admission_wait_timeout.": "stop_admission_wait_timeout",
            "Native stop diagnostic: context_canceled.": "stop_context_canceled",
            "Native stop diagnostic: inspection_failed.": "stop_inspection_failed",
            "Native stop diagnostic: missing_final_metadata.": "stop_missing_final_metadata",
            "Native stop diagnostic: forced_termination.": "stop_forced_termination",
            "Native stop diagnostic: watchdog_failure.": "stop_watchdog_failure",
            "Native stop diagnostic: unclean_exit.": "stop_unclean_exit",
            "Native stop diagnostic: control_response_lost_unclassified.": "stop_control_response_lost_unclassified",
            "Native stop diagnostic: control_response_lost_process_probe_failed.": "stop_control_response_lost_process_probe_failed",
            "Native stop diagnostic: control_response_lost_process_wait_timeout.": "stop_control_response_lost_process_wait_timeout",
            "Native stop diagnostic: control_response_lost_admission_wait_timeout.": "stop_control_response_lost_admission_wait_timeout",
            "Native stop diagnostic: control_response_lost_inspection_failed.": "stop_control_response_lost_inspection_failed",
            "Native stop diagnostic: control_response_lost_missing_final_metadata.": "stop_control_response_lost_missing_final_metadata",
            "Native stop diagnostic: control_response_lost_forced_termination.": "stop_control_response_lost_forced_termination",
            "Native stop diagnostic: control_response_lost_watchdog_failure.": "stop_control_response_lost_watchdog_failure",
            "Native stop diagnostic: control_response_lost_unclean_exit.": "stop_control_response_lost_unclean_exit",
            "Backup operation failed; inspect saving/restore recovery state before retrying. Local data may be partial.": "backup_internal_failure",
            "backup execution unavailable": "backup_execution_unavailable",
            "backup cannot verify JVM state": "backup_process_state_unavailable",
            "backup cannot verify JVM identity": "backup_process_identity_unavailable",
            "online backup console unavailable": "backup_console_unavailable",
            "managed JVM identity is unavailable": "backup_process_identity_unavailable",
            "managed JVM is not running with a healthy control channel": "backup_console_unhealthy",
            "managed JVM generation changed during command verification": "backup_process_generation_changed",
            "managed JVM is no longer ready for command verification": "backup_process_not_ready",
            "active backup job authority unavailable": "backup_job_authority_unavailable",
            "backup requester unavailable": "backup_requester_unavailable",
            "active operator access required": "backup_operator_required",
            "outstanding saving recovery blocks a new backup": "backup_saving_recovery_blocked",
            "saving or restore recovery must complete before changing server data": "backup_recovery_blocked",
            "restore marker requires reconciliation before changing server data": "backup_restore_reconciliation_required",
            "saved world layout is absent, ambiguous or unsupported": "backup_world_layout_unavailable",
            "possible credential file in world; export refused": "backup_world_credential_file",
            "world contains an unsafe path, link, or special file": "backup_world_unsafe_path",
            "world files changed during capture; retry or use a save-lease backup": "backup_world_changed",
            "world exceeds export count, size, depth, or time bounds": "backup_world_limits_exceeded",
            "unknown world layout version": "backup_world_version_unknown",
            "world layout predates 1.12.2": "backup_world_version_unsupported",
            "unknown server flavor": "backup_world_flavor_unknown",
            "world data requires a local filesystem drive": "backup_world_filesystem_unsupported",
            "world discovery is not configured": "backup_world_discovery_unavailable",
            "backup contains unsafe, inconsistent, or corrupt data": "backup_data_invalid",
            "choose world or full backup": "backup_kind_invalid",
            "invalid backup trigger": "backup_trigger_invalid",
            "console job session requires a live execution and callback": "backup_console_session_invalid",
            "native console is unavailable": "backup_console_unavailable",
        }
        process_stages = {
            "boot_identity",
            "proc_stat", "proc_executable", "proc_working_directory",
            "broker_path", "broker_invoke", "broker_decode", "broker_identity",
            "process_metadata",
        }
        try:
            page = self.request("/api/v1/jobs/" + safe_id(identifier) + "/logs?after=0&limit=500")
        except Exception:
            return ["diagnostics_unavailable"]
        logs = page.get("logs", []) if isinstance(page, dict) else []
        if not isinstance(logs, list) or len(logs) > 500:
            return ["diagnostics_bound"]
        codes = set()
        for line in logs:
            text = line.get("message") if isinstance(line, dict) else None
            if isinstance(text, str) and len(text) <= 8192 and text in messages:
                codes.add(messages[text])
            elif isinstance(text, str) and AUTHORED_MESSAGE.fullmatch(text) and not text.startswith("Native stop "):
                # Unknown authored-shape messages (letters and sentence punctuation
                # only: no digits, paths, URLs, assignments or causes) are reported
                # as a short fingerprint for matching against source constants.
                codes.add("message_sha256_" + hashlib.sha256(text.encode("utf-8")).hexdigest()[:16])
            if isinstance(text, str) and len(text) <= 128:
                match = re.fullmatch(r"Native stop process API: ([a-z_]{1,48})\.", text)
                if match and match.group(1) in process_stages:
                    codes.add("stop_process_api_" + match.group(1))
            if isinstance(text, str) and len(text) <= 32:
                match = re.fullmatch(r"Native stop OS error: ([1-9][0-9]{0,4})\.", text)
                if match and int(match.group(1)) <= 65535:
                    codes.add("stop_native_os_error_" + match.group(1))
        return sorted(codes) or ["unclassified"]

    def console_tail(self, keep=80, pages=40):
        # Failure-only CI diagnostics for a disposable runner. Lines come from
        # the shipping console API, which already applies product redaction;
        # this adds a printable-ASCII filter, a per-line bound and a drop rule
        # for anything that looks like a credential assignment.
        lines, cursor = [], 0
        try:
            for _ in range(pages):
                page = self.request(PREFIX + "/console/logs?after=" + str(int(cursor)) + "&limit=500")
                batch = page.get("lines") or []
                for line in batch:
                    text = line.get("message") if isinstance(line, dict) else None
                    if isinstance(text, str):
                        lines.append(text)
                lines = lines[-keep:]
                following = page.get("next_cursor")
                if not batch or not isinstance(following, int) or following <= cursor:
                    break
                cursor = following
        except Exception:
            return ["console_tail_unavailable"]
        safe = []
        for text in lines:
            text = "".join(c for c in text if 32 <= ord(c) < 127)[:240]
            if CREDENTIAL_HINT.search(text):
                text = "[line withheld: credential-like content]"
            safe.append(text)
        return safe

    def world_diagnostics(self):
        # Public discovery enums plus warning fingerprints only; never paths,
        # level names or raw warning text.
        try:
            value = self.request(PREFIX + "/world").get("world") or {}
        except Exception:
            return {"available": False}
        def enum(item):
            return item if isinstance(item, str) and re.fullmatch(r"[a-z0-9_]{1,32}", item) else "unclassified"
        warnings = value.get("warnings") if isinstance(value.get("warnings"), list) else []
        return {"available": True, "state": enum(value.get("state")), "layout": enum(value.get("layout")),
                "dimension_states": sorted(enum(d.get("state")) for d in (value.get("dimensions") or [])[:16] if isinstance(d, dict)),
                "warnings": sorted("message_sha256_" + hashlib.sha256(w.encode("utf-8")).hexdigest()[:16]
                                   for w in warnings[:8] if isinstance(w, str) and AUTHORED_MESSAGE.fullmatch(w))}

    def console_diagnostics(self):
        # Read-only status, with a short independent deadline. Never retain the
        # native reason text, source fields, credentials, or raw response body.
        reasons = {
            "Fresh native readiness has not been verified.": "readiness_unverified",
            "Fresh native readiness could not be verified.": "readiness_unverified",
            "No managed JVM identity has been recorded.": "identity_absent",
            "The managed JVM is not running.": "process_stopped",
            "The managed JVM is stopping or has an unresolved control failure.": "process_control_unresolved",
            "The native server has not acknowledged world readiness.": "world_not_ready",
            "native management discovery or protocol version is unsupported": "discovery_unsupported",
            "native management discovery contains invalid methods": "discovery_invalid_methods",
            "native management discovery contains duplicate methods": "discovery_duplicate_methods",
            "authenticated native management connection failed": "management_connection_failed",
            "native readiness status method is unavailable": "status_method_unavailable",
            "native readiness result is invalid": "status_result_invalid",
            "a required native setting is unavailable": "required_setting_unavailable",
            "native gamerule discovery is unavailable": "gamerule_discovery_unavailable",
            "native gamerule response was invalid": "gamerule_result_invalid",
            "required native boolean rule is ambiguous or unsupported": "required_rule_unsupported",
            "required native rule was not discovered": "required_rule_missing",
            "required native setting differs from the desired value": "required_setting_mismatch",
            "native rule update is unavailable": "rule_update_unavailable",
            "native rule update returned an invalid acknowledgement": "rule_ack_invalid",
            "native rule update was not acknowledged exactly": "rule_ack_mismatch",
            "native rule readback did not match the desired value": "rule_readback_mismatch",
            "Fresh native readiness and required native rule values are verified. Plugin and mod gameplay overrides are unverified.": "native_ready",
        }
        try:
            response = self.request(PREFIX + "/console/status", timeout=5)
        except Exception:
            return {"diagnostic_available": False, "reason_code": "status_unavailable"}
        state = response.get("state") if isinstance(response, dict) else None
        if not isinstance(state, dict):
            return {"diagnostic_available": False, "reason_code": "status_malformed"}
        status = state.get("status")
        reason = state.get("reason")
        result = {"diagnostic_available": True,
                  "status": status if status in ("unknown", "stopped", "starting", "stopping", "running", "crashed", "settings_unverified", "ready") else "unclassified",
                  "reason_code": reasons.get(reason, "unclassified") if isinstance(reason, str) else "unclassified"}
        for key in ("process_running", "control_connected", "game_ready", "required_settings_verified", "ready_for_use", "logs_available"):
            if type(state.get(key)) is bool:
                result[key] = state[key]
        return result

    def lifecycle(self, operation, **kwargs):
        return self.job(self.request(PREFIX + "/lifecycle", {"operation": operation, **kwargs}, 202), 900 if operation == "install" else 300)


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        raise Failure("api_redirect_refused")


class GameClient:
    def __init__(self, mode, tuple_config):
        self.tuple_config = tuple_config
        self.process = subprocess.Popen(["node", str(HERE / "game-client/client.cjs"), "--mode", mode,
                                         "--version", tuple_config.minecraft_version] +
                                        (["--chunk-batches", "optional"] if tuple_config.chunk_batches_optional else []),
                       stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                       encoding="utf-8", errors="replace")
        self.lines = queue.Queue(maxsize=8)
        self.closed = False
        self.errors = []
        self.thread = threading.Thread(target=self._read, daemon=True)
        self.thread.start()
        self.error_thread = threading.Thread(target=self._read_errors, daemon=True)
        self.error_thread.start()

    def _read_errors(self):
        # Bounded local client stderr (offline loopback client; no credentials),
        # printed only when a disconnect fails.
        total = 0
        for line in self.process.stderr:
            total += len(line)
            if total > 16384:
                return
            self.errors.append("".join(c for c in line.rstrip() if 32 <= ord(c) < 127)[:240])

    def print_errors(self):
        for text in self.errors[-40:]:
            print("CLIENT " + ("[line withheld: credential-like content]" if CREDENTIAL_HINT.search(text) else text),
                  file=sys.stderr, flush=True)

    def _read(self):
        while True:
            line = self.process.stdout.readline(8193)
            if not line:
                value = None
            elif len(line) > 8192:
                value = {"event": "failure", "code": "client_output_bound"}
            else:
                try:
                    value = json.loads(line)
                except ValueError:
                    value = {"event": "failure", "code": "client_output_invalid"}
            try:
                self.lines.put(value, timeout=1)
            except queue.Full:
                return
            if value is None:
                return

    def ready(self):
        try:
            value = self.lines.get(timeout=65)
        except queue.Empty:
            raise Failure("client_readiness_timeout") from None
        require(isinstance(value, dict), "client_ended_before_ready")
        if value.get("event") == "failure":
            code = value.get("code")
            if not isinstance(code, str) or not re.fullmatch(r"client_[a-z_]{1,64}", code):
                code = "client_unclassified"
            raise Failure(code)
        require(value.get("event") == "ready" and value.get("version") == self.tuple_config.minecraft_version and
                value.get("protocol_client") == "minecraft-protocol@1.68.0" and
                value.get("protocol_data") == "minecraft-data@3.117.0", "client_readiness_invalid")
        expected_capabilities = dict(self.tuple_config.protocol_capabilities)
        reported_capabilities = value.get("protocol_capabilities")
        require(isinstance(reported_capabilities, dict) and set(reported_capabilities) == set(expected_capabilities) and
                all(type(v) is bool for v in reported_capabilities.values()) and reported_capabilities == expected_capabilities,
                "client_protocol_capability_mismatch")
        required_counts = ["chunks", "teleports", "keepalives"]
        if expected_capabilities["chunk_batch"] and not self.tuple_config.chunk_batches_optional:
            required_counts.append("chunk_batches")
        require(all(type(value.get(k)) is int and 0 < value[k] < 100000 for k in required_counts), "client_packets_missing")
        if not expected_capabilities["chunk_batch"]:
            require("chunk_batches" not in value, "client_protocol_capability_mismatch")
        require(type(value.get("initial_yaw")) in (int, float) and math.isfinite(value["initial_yaw"]), "client_yaw_invalid")
        keys = ["version", "protocol_client", "protocol_data", "protocol_capabilities", "initial_yaw", "sent_yaw", "chunks", "teleports", "keepalives"]
        if expected_capabilities["chunk_batch"]:
            require(type(value.get("chunk_batches")) is int and 0 <= value["chunk_batches"] < 100000 and
                    value.get("chunk_batches_optional") is self.tuple_config.chunk_batches_optional, "client_packets_missing")
            keys += ["chunk_batches", "chunk_batches_optional"]
        return {key: value[key] for key in keys}

    def alive(self):
        require(self.process.poll() is None and self.lines.empty(), "client_not_alive")

    def close(self):
        if self.closed:
            return
        self.closed = True
        try:
            self.process.stdin.write("close\n")
            self.process.stdin.flush()
            code = self.process.wait(timeout=8)
            if code != 0:
                self.thread.join(timeout=5)
                self.error_thread.join(timeout=5)
                failure = self._pending_failure()
                self.print_errors()
                raise Failure("client_disconnect_failed", client_failure=failure, exit_code=code)
        except (BrokenPipeError, subprocess.TimeoutExpired):
            self.process.kill()
            self.process.wait(timeout=8)
            raise Failure("client_disconnect_timeout") from None
        finally:
            self.process.stdin.close()
            self.process.stdout.close()
            self.process.stderr.close()

    def _pending_failure(self):
        # Report only the client's fixed failure code, if it emitted one.
        while True:
            try:
                value = self.lines.get(timeout=1)
            except queue.Empty:
                return "none_reported"
            if value is None:
                return "none_reported"
            if isinstance(value, dict) and value.get("event") == "failure":
                code = value.get("code")
                return code if isinstance(code, str) and re.fullmatch(r"client_[a-z_]{1,64}", code) else "client_unclassified"
            if isinstance(value, dict) and value.get("event") == "exit":
                codes = [c for c in [value.get("last_failure")] + list(value.get("suppressed") or [])
                         if isinstance(c, str) and re.fullmatch(r"client_[a-z_]{1,64}", c)]
                return "exit_" + ("failed" if value.get("failed") is True else "unfailed") + ("_suppressed_" + "_".join(codes) if codes else "")

def yaw_matches(actual, expected):
    return isinstance(actual, (float, int)) and math.isfinite(actual) and abs((actual - expected + 180) % 360 - 180) < .01


class NBT:
    """Small bounded read-only NBT decoder for actual playerdata (no dependency)."""
    def __init__(self, raw):
        require(len(raw) <= 1 << 20, "nbt_size")
        self.raw = raw
        self.offset = 0
        self.nodes = 0

    def take(self, count):
        require(0 <= count <= len(self.raw) - self.offset, "nbt_truncated")
        value = self.raw[self.offset:self.offset + count]
        self.offset += count
        return value

    def number(self, fmt):
        return struct.unpack(">" + fmt, self.take(struct.calcsize(fmt)))[0]

    def string(self):
        return self.take(self.number("H")).decode("utf-8", errors="strict")

    def count(self):
        count = self.number("i")
        require(0 <= count <= 65536, "nbt_count")
        return count

    def tag(self, kind, depth=0):
        self.nodes += 1
        require(depth <= 32 and self.nodes <= 100000, "nbt_complexity")
        if kind in {1, 2, 3, 4, 5, 6}:
            return self.number({1: "b", 2: "h", 3: "i", 4: "q", 5: "f", 6: "d"}[kind])
        if kind == 7:
            return self.take(self.count())
        if kind == 8:
            return self.string()
        if kind == 9:
            item = self.number("B")
            return [self.tag(item, depth + 1) for _ in range(self.count())]
        if kind == 10:
            result = {}
            while True:
                item = self.number("B")
                if item == 0:
                    return result
                name = self.string()
                require(name not in result, "nbt_duplicate")
                result[name] = self.tag(item, depth + 1)
        if kind in {11, 12}:
            return [self.number("i" if kind == 11 else "q") for _ in range(self.count())]
        raise Failure("nbt_tag_invalid")


def player_yaw(raw):
    # gzip.decompress has no allocation bound; use a limited streaming read.
    with gzip.GzipFile(fileobj=io.BytesIO(raw)) as stream:
        unpacked = stream.read((1 << 20) + 1)
    parser = NBT(unpacked)
    require(parser.number("B") == 10, "nbt_root")
    parser.string()
    root = parser.tag(10)
    require(parser.offset == len(unpacked), "nbt_trailing")
    rotation = root.get("Rotation")
    require(isinstance(rotation, list) and len(rotation) == 2 and
            type(rotation[0]) in (int, float) and math.isfinite(rotation[0]), "nbt_rotation")
    return rotation[0]


def offline_uuid():
    value = bytearray(hashlib.md5(b"OfflinePlayer:AcceptanceBot", usedforsecurity=False).digest())
    value[6] = (value[6] & 15) | 48
    value[8] = (value[8] & 63) | 128
    return str(uuid.UUID(bytes=bytes(value)))


def archive_evidence(path, expected_yaw, online, tuple_config):
    """Verify real bytes against shipping manifest, without extracting entries."""
    with zipfile.ZipFile(path) as archive:
        entries = archive.infolist()
        require(0 < len(entries) <= 50000, "archive_entries")
        names = set()
        folded = set()
        total = 0
        for entry in entries:
            name = entry.filename
            pure = PurePosixPath(name)
            require(name.lower() not in folded, "archive_duplicate")
            require(not pure.is_absolute() and all(p not in {".", ".."} for p in pure.parts) and
                    str(pure) == name and "\\" not in name and ":" not in name and
                    not any(ord(c) < 32 for c in name), "archive_path")
            require(entry.file_size <= 256 << 20 and not entry.flag_bits & 1 and
                    (entry.external_attr >> 16) & 0o170000 in {0, 0o100000}, "archive_entry_type")
            names.add(name)
            folded.add(name.lower())
            total += entry.file_size
        require(total <= 512 << 20, "archive_expansion_bound")
        require("backup-manifest.json" in names, "archive_manifest_missing")
        require(archive.getinfo("backup-manifest.json").file_size <= 4 << 20, "archive_manifest_bound")
        manifest = json.loads(archive.read("backup-manifest.json"))
        require(manifest.get("instance_id") == INSTANCE and manifest.get("minecraft_version") == tuple_config.minecraft_version and
                manifest.get("kind") == "full" and manifest.get("world_present") is True, "archive_manifest_identity")
        require(manifest.get("capture_mode") == ("acknowledged_native_save_lease" if online else "stopped_native_admission"), "archive_capture_mode")
        listed = set()
        for entry in manifest["files"]:
            name = "server/" + entry["path"]
            require(name in names and name not in listed and SHA256.fullmatch(entry["sha256"]), "archive_manifest_entry")
            require(archive.getinfo(name).file_size == entry["size"], "archive_manifest_size")
            value = hashlib.sha256()
            with archive.open(name) as stream:
                for chunk in iter(lambda: stream.read(1 << 20), b""):
                    value.update(chunk)
            require(value.hexdigest() == entry["sha256"], "archive_manifest_hash")
            listed.add(name)
        require(names == listed | {"backup-manifest.json"}, "archive_unmanifested_entry")
        # Player data moved between layouts (playerdata/ through 1.21; 26.1
        # namespaced folders), so require exactly one save for the fixed
        # offline player anywhere under the world root.
        require("server/world/level.dat" in names, "archive_player_world_missing")
        if tuple_config.client:
            players = sorted(n for n in names if n.startswith("server/world/") and n.endswith("/" + offline_uuid() + ".dat"))
            require(len(players) == 1, "archive_player_world_missing")
            name = players[0]
            require(archive.getinfo(name).file_size <= 1 << 20, "archive_player_bound")
            require(yaw_matches(player_yaw(archive.read(name)), expected_yaw), "archive_player_marker_mismatch")
        require(not any(n.endswith("/manager.db") or n == "server/manager.db" for n in names), "archive_contains_manager_db")
        level = [e["sha256"] for e in manifest["files"] if e["path"] == "world/level.dat"]
        require(len(level) == 1, "archive_level_entry")
        return {"sha256": digest(path), "capture_mode": manifest["capture_mode"], "files_verified": len(listed),
                "player_marker_yaw": expected_yaw if tuple_config.client else None,
                "world_and_playerdata_verified": tuple_config.client, "level_dat_sha256": level[0]}


def download_archive(api, record, destination):
    identifier = safe_id(record["id"])
    with api.open(PREFIX + "/backups/" + identifier + "/download") as response:
        expected = response.headers.get("X-Archive-SHA256", "")
        require(SHA256.fullmatch(expected) and response.headers.get_content_type() == "application/zip", "archive_download_headers")
        total = 0
        with open(destination, "xb") as stream:
            while True:
                chunk = response.read(1 << 20)
                if not chunk:
                    break
                total += len(chunk)
                require(total <= 512 << 20, "archive_download_bound")
                stream.write(chunk)
    require(digest(destination) == expected == record["checksum"]["value"], "archive_download_hash")


WINDOWS_SNAPSHOT_SCRIPT = r'''$ErrorActionPreference='Stop'
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using FILETIME = System.Runtime.InteropServices.ComTypes.FILETIME;
using System.Text;
public sealed class GameAcceptanceProcessSnapshot {
 public uint pid;
 public string image;
 public string created;
}
public static class GameAcceptanceNativeIdentity {
 [DllImport("kernel32.dll", SetLastError=true)] static extern IntPtr OpenProcess(uint access, bool inherit, uint pid);
 [DllImport("kernel32.dll", SetLastError=true)] static extern bool GetProcessTimes(IntPtr process, out FILETIME created, out FILETIME exited, out FILETIME kernel, out FILETIME user);
 [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)] static extern bool QueryFullProcessImageName(IntPtr process, uint flags, StringBuilder image, ref uint length);
 [DllImport("kernel32.dll", SetLastError=true)] static extern uint GetProcessId(IntPtr process);
 [DllImport("kernel32.dll", SetLastError=true)] static extern uint WaitForSingleObject(IntPtr handle, uint milliseconds);
 [DllImport("kernel32.dll", SetLastError=true)] static extern bool CloseHandle(IntPtr handle);
 public static GameAcceptanceProcessSnapshot Snapshot(uint pid) {
  IntPtr handle = OpenProcess(0x00101000, false, pid);
  if (handle == IntPtr.Zero) throw new InvalidOperationException("native_open");
  try {
   if (WaitForSingleObject(handle, 0) != 258 || GetProcessId(handle) != pid) throw new InvalidOperationException("native_binding");
   FILETIME created, exited, kernel, user;
   if (!GetProcessTimes(handle, out created, out exited, out kernel, out user)) throw new InvalidOperationException("native_times");
   var image = new StringBuilder(32768); uint length = 32768;
   if (!QueryFullProcessImageName(handle, 0, image, ref length)) throw new InvalidOperationException("native_image");
   if (WaitForSingleObject(handle, 0) != 258) throw new InvalidOperationException("native_exited");
   return new GameAcceptanceProcessSnapshot {
    pid = pid, image = image.ToString(),
    created = ((uint)created.dwHighDateTime).ToString("x8") + ((uint)created.dwLowDateTime).ToString("x8")
   };
  } finally { CloseHandle(handle); }
 }
}
'@
'''


def windows_native_identity(value, executable):
    # Query the original FILETIME from one pinned process handle. CIM datetime
    # has microsecond precision and cannot represent every native 100 ns tick.
    require(type(value["pid"]) is int and 1 < value["pid"] <= 0xffffffff, "native_identity_invalid")
    script = WINDOWS_SNAPSHOT_SCRIPT + "\n[GameAcceptanceNativeIdentity]::Snapshot(" + str(value["pid"]) + ") | ConvertTo-Json -Compress"
    try:
        # Add-Type compiles the helper on each call; a JVM starting alongside
        # can push that well past 20 s on hosted Windows runners.
        result = subprocess.run(["pwsh", "-NoProfile", "-Command", script], capture_output=True, timeout=90)
    except subprocess.TimeoutExpired as error:
        raise Failure("native_identity_timeout") from error
    require(result.returncode == 0, "native_process_absent")
    process = json.loads(result.stdout)
    require(type(process.get("pid")) is int and process["pid"] == value["pid"], "native_pid_mismatch")
    require(os.path.samefile(process["image"], executable), "native_image_mismatch")
    native_start = process.get("created")
    require(isinstance(native_start, str) and re.fullmatch(r"[a-f0-9]{16}", native_start), "native_creation_invalid")
    require(value["start_identity"].endswith(":" + native_start), "native_start_mismatch")
    return native_start


def native_identity():
    path = DATA / "instances" / INSTANCE / "state/identity.json"
    value = bounded_json(path, 32768)
    require(value["instance_id"] == INSTANCE and type(value["pid"]) is int and value["pid"] > 1, "native_identity_invalid")
    require(isinstance(value["start_identity"], str) and re.fullmatch(r"[a-zA-Z0-9:{}.-]{1,128}", value["start_identity"]), "native_start_identity_invalid")
    require(isinstance(value["java_checksum"]["value"], str) and SHA256.fullmatch(value["java_checksum"]["value"]), "native_java_checksum_invalid")
    executable = Path(value["executable"])
    require(executable.is_relative_to(DATA / "runtimes"), "native_runtime_path")
    require(Path(value["working_dir"]) == DATA / "instances" / INSTANCE / "server", "native_working_directory")
    if os.name == "nt":
        native_start = windows_native_identity(value, executable)
    else:
        proc = Path("/proc") / str(value["pid"])
        require(os.path.samefile(proc / "exe", executable) and
                os.path.samefile(proc / "cwd", value["working_dir"]), "native_image_mismatch")
        native_start = (proc / "stat").read_text().rsplit(")", 1)[1].split()[19]
        boot = Path("/proc/sys/kernel/random/boot_id").read_text().strip()
        require(value["start_identity"] == boot + ":" + native_start, "native_start_mismatch")
    return {"pid": value["pid"], "start_identity": value["start_identity"], "native_start": native_start,
            "java_runtime_id": value["java_runtime_id"], "java_sha256": value["java_checksum"]["value"]}


def runtime_evidence(detail, tuple_config):
    identifier = detail["instance"]["java_runtime_id"]
    major = tuple_config.java_major
    require(re.fullmatch(rf"temurin-{major}-(?:linux|windows)-x64-[a-f0-9]{{64}}", identifier), "managed_runtime_identifier")
    manifest = bounded_json(DATA / "runtimes" / identifier / ".runtime.json", 8 << 20)
    runtime = manifest["runtime"]
    checksum = manifest["verified_sha256"]
    require(isinstance(checksum, str) and SHA256.fullmatch(checksum) and identifier.endswith("-" + checksum) and
            runtime["id"] == identifier and
            runtime["vendor"] == "Eclipse Adoptium" and runtime["major"] == major and
            runtime["artifact"]["provider"] == "adoptium" and
            runtime["artifact"]["checksum"] == {"algorithm": "sha256", "value": checksum} and
            runtime["artifact"]["source_url"].startswith(f"https://github.com/adoptium/temurin{major}-binaries/releases/download/"), "managed_runtime_provenance")
    require(isinstance(runtime["version"], str) and re.fullmatch(r"[0-9][A-Za-z0-9.+_-]{0,99}", runtime["version"]), "managed_runtime_version")
    parse_time(manifest["verified_at"])
    return {"vendor": runtime["vendor"], "major": major, "version": runtime["version"], "archive_sha256": checksum,
            "source": "official-adoptium-metadata-and-publisher-download", "verified_at": manifest["verified_at"]}


def lease_evidence(job_id, off, on):
    uri = (DATA / "manager.db").as_uri() + "?mode=ro"
    with sqlite3.connect(uri, uri=True, timeout=5) as connection:
        records = connection.execute("SELECT state,expires_at,updated_at FROM backup_leases WHERE instance_id=? AND job_id=?", (INSTANCE, job_id)).fetchall()
    require(len(records) == 1 and records[0][0] == "released", "backup_lease_not_released")
    expiry = parse_time(records[0][1])
    released = parse_time(records[0][2])
    require(released < expiry and off and on, "backup_save_ack_missing")
    return {"journal_state": "released", "released_before_deadline": True,
            "save_off_console_ack": True, "save_on_console_ack": True,
            "flush_ack_evidence": "successful-shipping-backup-and-acknowledged-native-save-lease-manifest"}


def save_acknowledgements(minecraft_version):
    # Mirrors internal/console/legacy.go: 1.12 predates the Brigadier wording.
    if minecraft_version.startswith("1.12."):
        return ("Turned off world auto-saving",), ("Turned on world auto-saving",)
    return ("Automatic saving is now disabled",), ("Automatic saving is now enabled", "Saving is already turned on")


def console_save_evidence(api, cursor, minecraft_version):
    off_messages, on_messages = save_acknowledgements(minecraft_version)
    deadline = time.monotonic() + 20
    off, on = False, False
    while time.monotonic() < deadline:
        page = api.request(PREFIX + "/console/logs?after=" + str(cursor) + "&limit=500")
        require(not page.get("gap"), "backup_console_gap")
        for line in page["lines"]:
            message = line.get("message", "")
            off = off or any(text in message for text in off_messages)
            on = on or any(text in message for text in on_messages)
        cursor = page["next_cursor"]
        if off and on:
            return off, on
        time.sleep(1)
    return off, on


THREAD_HEADER = re.compile(r'^"([^"\r\n]{1,120})" .*$')
THREAD_STATE = re.compile(r"^\s+java\.lang\.Thread\.State: [A-Z_]{1,32}(?: \(.{1,80}\))?$")
THREAD_FRAME = re.compile(r"^\s+(?:at [\w$.<>/@-]{1,200}\([\w$.:@/ -]{0,160}\)|- (?:waiting|parking|locked) .{1,160})$")


def run_as_system(scratch, command):
    """Run one fixed cmd line as LocalSystem through a one-shot scheduled task
    (the service-owned JVM is not accessible to the runner account)."""
    script = Path(scratch) / "system.cmd"
    script.write_text(command + "\r\n")
    name = "GameAcceptanceSystem"
    ps = ("$a = New-ScheduledTaskAction -Execute 'cmd.exe' -Argument '/c \"%s\"';"
          "Register-ScheduledTask -TaskName %s -Action $a -User 'NT AUTHORITY\\SYSTEM' -RunLevel Highest -Force | Out-Null;"
          "Start-ScheduledTask -TaskName %s; Start-Sleep -Milliseconds 500;"
          "for ($i = 0; $i -lt 60 -and (Get-ScheduledTask -TaskName %s).State -ne 'Ready'; $i++) { Start-Sleep -Milliseconds 500 };"
          "Unregister-ScheduledTask -TaskName %s -Confirm:$false") % (script, name, name, name, name)
    try:
        # Cold pwsh plus task registration can exceed a minute on busy runners.
        subprocess.run(["pwsh", "-NoProfile", "-Command", ps], capture_output=True, timeout=180)
    except subprocess.TimeoutExpired as error:
        raise Failure("system_task_timeout") from error


def crash_game(identity):
    """Simulate a JVM crash: terminate exactly the recorded game process."""
    pid = identity["pid"]
    require(native_identity()["start_identity"] == identity["start_identity"], "crash_target_changed")
    if os.name == "nt":
        with tempfile.TemporaryDirectory(prefix="minecraft-game-crash-") as scratch:
            run_as_system(scratch, "@taskkill /F /PID %d" % pid)
    else:
        import signal
        os.kill(pid, signal.SIGKILL)
    deadline = time.monotonic() + 30
    while time.monotonic() < deadline:
        try:
            if native_identity()["start_identity"] != identity["start_identity"]:
                return
        except (Failure, OSError):
            return
        time.sleep(0.5)
    raise Failure("crash_injection_ineffective")


def await_recovery(api, identity, minimum, limit):
    """Wait for the manager to relaunch after a crash; return the delay."""
    crashed = time.monotonic()
    while time.monotonic() < crashed + limit:
        try:
            current = native_identity()
        except (Failure, OSError, KeyError, ValueError):
            current = None
        if current and current["start_identity"] != identity["start_identity"]:
            delay = time.monotonic() - crashed
            require(delay >= minimum - 2, "crash_retry_too_early")
            wait_game(api)
            return round(delay, 1)
        time.sleep(1)
    raise Failure("crash_retry_absent", recovery=recovery_summary(api))


def recovery_summary(api):
    value = api.request(PREFIX + "/recovery")
    states = [a.get("state") for a in value.get("attempts", []) if isinstance(a, dict)]
    blocked = []
    for attempt in value.get("attempts", [])[:8]:
        job = attempt.get("job_id") if isinstance(attempt, dict) and attempt.get("state") == "blocked" else None
        if isinstance(job, str) and re.fullmatch(r"[A-Za-z0-9_-]{1,64}", job):
            # Authored job messages only, as codes or short fingerprints.
            blocked.extend(api.job_diagnostics(job))
    return {"enabled": value.get("enabled") is True,
            "attempt_states": [s if isinstance(s, str) and re.fullmatch(r"[a-z_]{1,32}", s) else "unclassified" for s in states][:8],
            "blocked_job_diagnostics": sorted(set(blocked))[:8],
            "suspended": "Three restart attempts" in str(value.get("reason", ""))}


def windows_thread_dump(pid, java_major):
    """Failure-only diagnostic: dump the stalled JVM's threads as SYSTEM.

    The service-owned JVM runs as LocalSystem, so the runner's own JDK jcmd
    attaches through a one-shot SYSTEM scheduled task. Only thread names,
    states and stack frames are printed (bounded); no arguments or env."""
    home = os.environ.get("JAVA_HOME_%d_X64" % java_major)
    if not home or not (Path(home) / "bin" / "jcmd.exe").is_file():
        print("THREADS unavailable no_matching_jdk", file=sys.stderr, flush=True)
        return
    with tempfile.TemporaryDirectory(prefix="minecraft-game-threads-") as scratch:
        out = Path(scratch) / "threads.txt"
        run_as_system(scratch, '@"%s" %d Thread.print -l > "%s" 2>&1' % (Path(home) / "bin" / "jcmd.exe", pid, out))
        try:
            lines = out.read_text(errors="replace").splitlines()
        except OSError:
            print("THREADS unavailable no_output", file=sys.stderr, flush=True)
            return
    printed = 0
    frames = 0
    for line in lines:
        if printed >= 600:
            break
        if THREAD_HEADER.match(line):
            frames = 0
            print("THREADS " + THREAD_HEADER.match(line).group(0)[:200], file=sys.stderr)
        elif THREAD_STATE.match(line) or (THREAD_FRAME.match(line) and frames < 14):
            frames += 1
            print("THREADS " + line.rstrip()[:220], file=sys.stderr)
        else:
            continue
        printed += 1
    print("THREADS end lines=%d" % printed, file=sys.stderr, flush=True)


def stall_watch(identity, java_major, after=40):
    """On Windows, dump JVM threads if a deliberate stop is still pending."""
    if os.name != "nt":
        return None
    done = threading.Event()
    def watch():
        if done.wait(after):
            return
        try:
            if native_identity()["start_identity"] != identity["start_identity"]:
                return
        except Exception:
            return
        try:
            windows_thread_dump(identity["pid"], java_major)
        except Exception as error:
            print("THREADS failed " + type(error).__name__, file=sys.stderr, flush=True)
    threading.Thread(target=watch, daemon=True).start()
    return done


def wait_game(api):
    until = time.monotonic() + 180
    transient = 0
    while time.monotonic() < until:
        try:
            state = api.request(PREFIX + "/console/status")["state"]
        except Failure as error:
            # Status answers 503 while a just-replaced JVM's identity or
            # process cannot be read yet (crash recovery). Tolerate a short
            # run of those; anything else, or a persistent 503, fails.
            if error.code != "api_http_status" or error.evidence.get("http_status") != 503 or transient >= 10:
                raise
            transient += 1
            time.sleep(2)
            continue
        transient = 0
        if all(state.get(k) is True for k in ("process_running", "control_connected", "game_ready", "required_settings_verified", "ready_for_use")):
            return
        time.sleep(2)
    raise Failure("game_readiness_timeout", console_diagnostics=api.console_diagnostics())


def execute(output, report, tuple_config):
    api = API()
    client = None
    def phase(name):
        report["phase"] = name
        output.joinpath("game-summary.json").write_text(json.dumps(report, indent=2))
        print("PHASE " + name, flush=True)
    def disconnect():
        nonlocal client
        if client:
            client.close()
            client = None
    def connect(mode, expected=None):
        nonlocal client
        if not tuple_config.client:
            report.setdefault("client_connections_skipped", []).append(mode)
            return None
        if client:
            client.close()
            client = None
            time.sleep(2)  # allow the server's asynchronous disconnect/save task
        client = GameClient(mode, tuple_config)
        evidence = client.ready()
        if expected is not None:
            require(yaw_matches(evidence["initial_yaw"], expected), "reconnect_marker_mismatch")
        report.setdefault("client_connections", []).append({"mode": mode, **evidence})
        return evidence
    try:
        phase("empty_setup")
        ready()
        require(api.request("/api/v1/auth/status")["needs_setup"] is True, "canonical_database_not_empty")
        setup = api.request("/api/v1/auth/setup", {"username": "game-acceptance-admin", "password": secrets.token_urlsafe(40)}, 201)
        require(setup["user"]["role"] == "admin", "setup_admin_role")
        me = api.request("/api/v1/auth/me")
        api.csrf = me.get("csrf_token")
        require(isinstance(api.csrf, str) and 0 < len(api.csrf) <= 256, "csrf_unavailable")
        require(me["user"]["id"] == setup["user"]["id"], "setup_session_identity")
        phase("instance_create")
        game_config = {"motd": "Disposable hosted acceptance", "difficulty": "peaceful", "game_mode": "creative", "max_players": 2,
                       "online_mode": False, "pvp": False, "view_distance": 2, "simulation_distance": 2,
                       "level_name": "world", "level_seed": "33",
                       "extra": {"spawn-protection": "0", "enforce-secure-profile": "false"}}
        # The typed API requires a valid desired value for every version.
        # Version projection omits it from legacy server.properties.
        if tuple_config.simulation_distance is not None:
            game_config["simulation_distance"] = tuple_config.simulation_distance
        draft = {"instance": {"id": INSTANCE, "name": "Disposable game acceptance", "flavor": tuple_config.flavor,
                 "minecraft_version": tuple_config.minecraft_version, "java_major": tuple_config.java_major,
                 "memory_mib": 1536, "game_port": 25565}, "accept_eula": True, "config": game_config}
        detail = api.request("/api/v1/instances", draft, 201)["detail"]
        require(detail["eula"]["accepted"] is True, "eula_not_accepted")
        phase("official_resolve_install")
        preview = api.request(PREFIX + "/lifecycle/preview", tuple_config.selection())
        require(preview["selection"] == tuple_config.selection(), "preview_selection")
        require(preview["requirements"]["java_major"] == tuple_config.java_major, "preview_java")
        preview_id = safe_id(preview["id"])
        artifacts = []
        for artifact in preview["artifacts"]:
            checksum = artifact["checksum"]
            require(checksum.get("algorithm") in {"sha1", "sha256"} and isinstance(checksum.get("value"), str) and
                    re.fullmatch(r"[a-f0-9]{40}|[a-f0-9]{64}", checksum["value"]) and
                    type(artifact.get("size")) is int and 0 < artifact["size"] <= 512 << 20, "preview_artifact_invalid")
            artifacts.append({"algorithm": checksum["algorithm"], "checksum": checksum["value"], "size": artifact["size"]})
        require(artifacts, "preview_artifacts_missing")
        report["server_artifacts"] = artifacts
        api.lifecycle("install", preview_id=preview_id)
        detail = api.request(PREFIX)["detail"]
        report["runtime"] = runtime_evidence(detail, tuple_config)
        phase("native_start_readiness")
        api.lifecycle("start")
        wait_game(api)
        report["first_native_identity"] = native_identity()
        phase("gameplay_marker_a")
        connect("mark-a")
        connect("observe", YAW_A)
        phase("online_backup")
        before = native_identity()
        old = {r["id"] for r in api.request(PREFIX + "/backups")["backups"]}
        cursor = api.request(PREFIX + "/console/logs?after=0&limit=500")["next_cursor"]
        backup_job = api.job(api.request(PREFIX + "/backups", {"kind": "full"}, 202), 240)
        require(native_identity() == before, "online_backup_replaced_game")
        if client:
            client.alive()
        off, on = console_save_evidence(api, cursor, tuple_config.minecraft_version)
        report["online_lease"] = lease_evidence(backup_job["id"], off, on)
        records = [r for r in api.request(PREFIX + "/backups")["backups"] if r["id"] not in old]
        require(len(records) == 1 and records[0]["state"] == "ready" and records[0]["protected"] is True and records[0]["trigger"] == "manual", "online_backup_record")
        backup = records[0]
        with tempfile.TemporaryDirectory(prefix="minecraft-game-private-") as scratch:
            archive = Path(scratch) / "online.zip"
            download_archive(api, backup, archive)
            report["online_backup"] = archive_evidence(archive, YAW_A, True, tuple_config)
            report["online_backup"]["native_identity_unchanged"] = True
            phase("gameplay_marker_b")
            connect("mark-b")
            connect("observe", YAW_B)
            disconnect()
            phase("deliberate_stop_restore")
            api.lifecycle("stop", emergency=True, confirmation=INSTANCE)
            require(api.request(PREFIX + "/lifecycle")["process_running"] is False, "stop_process_running")
            old = {r["id"] for r in api.request(PREFIX + "/backups")["backups"]}
            api.job(api.request(PREFIX + "/backups/" + safe_id(backup["id"]) + "/restore", {"confirmed": True}, 202), 300)
            safety = [r for r in api.request(PREFIX + "/backups")["backups"] if r["id"] not in old and r["trigger"] == "safety"]
            require(len(safety) == 1 and safety[0]["protected"] is True and safety[0]["state"] == "ready", "fresh_restore_safety_missing")
            safety_path = Path(scratch) / "safety.zip"
            download_archive(api, safety[0], safety_path)
            report["restore_safety_backup"] = archive_evidence(safety_path, YAW_B, False, tuple_config)
            require(report["restore_safety_backup"]["sha256"] != report["online_backup"]["sha256"], "safety_archive_not_distinct")
            # Independent of gameplay markers: the stopped server's restored
            # level.dat must equal the online archive's manifest entry.
            restored = DATA / "instances" / INSTANCE / "server" / "world" / "level.dat"
            require(digest(restored) == report["online_backup"]["level_dat_sha256"], "restored_level_mismatch")
            report["restored_level_dat_matches_online_backup"] = True
        phase("restored_reconnect")
        api.lifecycle("start")
        wait_game(api)
        connect("observe", YAW_A)
        disconnect()
        phase("manager_restart")
        api.lifecycle("autostart", enabled=True)
        before = native_identity()
        watch = stall_watch(before, tuple_config.java_major)
        try:
            control("restart")
        finally:
            if watch:
                watch.set()
        ready()
        require(api.request("/api/v1/auth/me")["user"]["id"] == setup["user"]["id"], "restart_session_lost")
        wait_game(api)
        after = native_identity()
        if os.name == "nt":
            require(after != before, "windows_restart_reused_game")
        else:
            require(after == before, "linux_restart_stopped_game")
        connect("observe", YAW_A)
        disconnect()
        report["manager_restart"] = {"linux_identity_preserved": os.name != "nt", "windows_autostart_new_identity": os.name == "nt", "restored_marker_preserved": tuple_config.client}
        # Crash recovery is enabled first, so the deliberate stop below also
        # proves an opted-in instance never restarts after an operator stop.
        api.request(PREFIX + "/recovery", {"enabled": True}, method="PUT")
        require(recovery_summary(api)["enabled"], "crash_recovery_not_enabled")
        phase("deliberate_stop_no_restart")
        watch = stall_watch(after, tuple_config.java_major)
        try:
            api.lifecycle("stop", emergency=True, confirmation=INSTANCE)
        finally:
            if watch:
                watch.set()
        # Scheduler's first crash retry would occur inside this observation.
        until = time.monotonic() + 65
        while time.monotonic() < until:
            require(api.request(PREFIX + "/lifecycle")["process_running"] is False, "deliberate_stop_restarted")
            time.sleep(2)
        report["deliberate_stop_no_restart_seconds"] = 65
        report["deliberate_stop_with_crash_recovery_enabled"] = True
        phase("crash_recovery_bounded")
        api.lifecycle("start")
        wait_game(api)
        delays = []
        for minimum in (10, 30, 60):
            crashed = native_identity()
            crash_game(crashed)
            delays.append(await_recovery(api, crashed, minimum, minimum + 150))
        crashed = native_identity()
        crash_game(crashed)
        # A fourth retry would be due 60 s after this crash; observe beyond it.
        until = time.monotonic() + 90
        while time.monotonic() < until:
            require(api.request(PREFIX + "/lifecycle")["process_running"] is False, "crash_retry_not_bounded")
            time.sleep(2)
        summary = recovery_summary(api)
        require(summary["suspended"] and summary["attempt_states"].count("admitted") >= 3, "crash_recovery_not_suspended")
        report["crash_recovery"] = {"retry_delays_seconds": delays, "suspended_after_three": True, **summary}
        report["passed"] = True
        phase("complete")
    finally:
        if client:
            try:
                client.close()
            except Failure:
                # Never let cleanup replace the original failure.
                if report.get("passed"):
                    raise
        if not report.get("passed") and api.csrf:
            for text in api.console_tail():
                print("CONSOLE " + text, file=sys.stderr, flush=True)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--minecraft-version", choices=tuple(TUPLES), required=True)
    parser.add_argument("--output", required=True)
    args = parser.parse_args()
    hosted()
    tuple_config = tuple_for(args.minecraft_version)
    output = safe_directory(args.output)
    report = {"scope": tuple_config.scope, "passed": False,
              "phase": "preflight", "minecraft_version": tuple_config.minecraft_version,
              "flavor": tuple_config.flavor, "loader_version": tuple_config.loader_version or None,
              "java_major": tuple_config.java_major, "os": "windows" if os.name == "nt" else "linux",
              "protocol_capabilities": dict(tuple_config.protocol_capabilities),
              "fixtures": ["disposable-empty-canonical-state", "eula-explicitly-accepted", "offline-auth-loopback-firewall", "creative-peaceful-world-seed-33", "player-view-yaw-marker"],
              "not_qualified": ["Microsoft-authenticated-client", "graphical-client", "other-version-flavor-host-tuples", "full-map-addons"]}
    if not tuple_config.client:
        # No released protocol client (minecraft-data) supports this version.
        report["fixtures"] = [f for f in report["fixtures"] if f != "player-view-yaw-marker"] + ["restored-level-dat-hash"]
        report["not_qualified"].append("protocol-client-gameplay")
        report["protocol_capabilities"] = {}
    try:
        execute(output, report, tuple_config)
    except Exception as error:
        report["failure"] = {"code": error.code, **error.evidence} if isinstance(error, Failure) else {"code": "unexpected_" + type(error).__name__}
        print("FAIL game acceptance phase=" + report["phase"] + " code=" + report["failure"]["code"], file=sys.stderr)
        if os.name == "nt":
            try:
                from manager_api import manager_log_summary
                manager_log_summary()
            except Exception as summary_error:  # diagnostics must not mask the failure
                print("MANAGERLOG unavailable " + type(summary_error).__name__, file=sys.stderr)
    finally:
        output.joinpath("game-summary.json").write_text(json.dumps(report, indent=2))
    return 0 if report["passed"] else 1


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Failure as error:
        print("FAIL game acceptance preflight code=" + error.code, file=sys.stderr)
        sys.exit(2)
