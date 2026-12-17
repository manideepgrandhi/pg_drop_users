#!/usr/bin/env bash
# Smoke tests for pg_drop_users.sh. No real database is needed:
# the fake servers are unreachable, so --dry-run must report them
# UNREACHABLE, make no changes, and exit 0.
#
# Usage: ./tests/test_dry_run.sh
# NOTE: scripts are always run via `bash ...`, never executed directly:
# GitHub's web upload strips the executable bit, so direct execution
# fails with exit 126 (Permission denied) in CI. See CI run 49942007386.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$SCRIPT_DIR"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

fail() { printf 'FAIL: %s\n' "$1" >&2; exit 1; }
pass() { printf 'PASS: %s\n' "$1"; }

# --- --help ---------------------------------------------------------------
bash "$SCRIPT_DIR/pg_drop_users.sh" --help | grep -q "Usage:" || fail "--help"
pass "--help"

# --- bash syntax ----------------------------------------------------------
bash -n "$SCRIPT_DIR/pg_drop_users.sh" || fail "bash -n"
pass "bash -n"

# --- dry run with fake servers / CLI users --------------------------------
cat > "$TMP/servers.txt" <<'EOF'
# fake servers for testing only
nonexistent-aurora-1.invalid
nonexistent-aurora-2.invalid:5434
EOF
cat > "$TMP/pg_drop_users.conf" <<'EOF'
admin_user = postgres
database = postgres
default_ports = 5432,5434
connect_timeout = 2
sslmode = require
protected_roles = postgres,rdsadmin,rds_superuser,cloudsqladmin,pg_*
email_to =
email_from =
mail_cmd = mailx
EOF

out="$(bash "$SCRIPT_DIR/pg_drop_users.sh" --conf "$TMP/pg_drop_users.conf" \
    --servers-file "$TMP/servers.txt" -u alice,bob --dry-run \
    --log "$TMP/run.log" --csv "$TMP/run.csv" 2>&1)" || fail "--dry-run exited non-zero"
echo "$out" | grep -q "UNREACHABLE" || fail "dry-run did not report UNREACHABLE"
echo "$out" | grep -q "5432" || fail "dry-run did not mention port 5432"
echo "$out" | grep -q "5434" || fail "dry-run did not mention port 5434"
echo "$out" | grep -qi "dry-run" || fail "dry-run did not say it was a dry run"
# No drop must have happened, and no email must have been sent in dry-run.
echo "$out" | grep -q "DROPPED" && fail "dry-run reported a drop"
test -f "$TMP/run.csv" || fail "CSV summary was not written"
grep -q "UNREACHABLE" "$TMP/run.csv" || fail "CSV does not record UNREACHABLE"
pass "--dry-run with unreachable servers, port fallback reported"

# --- invalid role name is rejected before any connection ------------------
if bash "$SCRIPT_DIR/pg_drop_users.sh" --conf "$TMP/pg_drop_users.conf" \
    --servers-file "$TMP/servers.txt" -u "alice; DROP TABLE x" --dry-run \
    --log "$TMP/run2.log" --csv "$TMP/run2.csv" >/dev/null 2>&1; then
    fail "invalid role name was accepted"
fi
pass "invalid role name rejected"

# --- PGPASSWORD is never echoed in the log --------------------------------
PGPASSWORD='s3cret-not-to-log' bash "$SCRIPT_DIR/pg_drop_users.sh" \
    --conf "$TMP/pg_drop_users.conf" \
    --servers-file "$TMP/servers.txt" -u alice --dry-run \
    --log "$TMP/run3.log" --csv "$TMP/run3.csv" >/dev/null 2>&1 || fail "dry-run with PGPASSWORD set failed"
if grep -q "s3cret-not-to-log" "$TMP/run3.log" "$TMP/run3.csv" 2>/dev/null; then
    fail "PGPASSWORD value appeared in a log/CSV"
fi
pass "PGPASSWORD never appears in log/CSV"

# --- shellcheck, if available ---------------------------------------------
if command -v shellcheck >/dev/null 2>&1; then
    shellcheck -S warning "$SCRIPT_DIR/pg_drop_users.sh" || fail "shellcheck"
    pass "shellcheck"
else
    printf 'SKIP: shellcheck not installed locally (CI runs it)\n'
fi

printf '\nAll smoke tests passed.\n'
