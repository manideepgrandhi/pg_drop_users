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

# --- --help lists the new options -----------------------------------------
bash "$SCRIPT_DIR/pg_drop_users.sh" --help | grep -q -- "--all-dbs" || fail "--help does not list --all-dbs"
bash "$SCRIPT_DIR/pg_drop_users.sh" --help | grep -q -- "--exclude-users" || fail "--help does not list --exclude-users"
bash "$SCRIPT_DIR/pg_drop_users.sh" --help | grep -q -- "--approve-all" || fail "--help does not list --approve-all"
bash "$SCRIPT_DIR/pg_drop_users.sh" --help | grep -q -- "--mail-cmd" || fail "--help does not list --mail-cmd"
bash "$SCRIPT_DIR/pg_drop_users.sh" --help | grep -q -- "--no-email" || fail "--help does not list --no-email"
pass "--help lists --all-dbs, --exclude-*, --approve-all, --mail-cmd / sendmail, --no-email"

# --- invalid mail_cmd is rejected before any connection -------------------
if bash "$SCRIPT_DIR/pg_drop_users.sh" --conf "$TMP/pg_drop_users.conf" \
    --servers-file "$TMP/servers.txt" -u alice --dry-run --mail-cmd bogus \
    --log "$TMP/run4.log" --csv "$TMP/run4.csv" >/dev/null 2>&1; then
    fail "invalid --mail-cmd was accepted"
fi
pass "invalid --mail-cmd rejected"

# --- --all-dbs dry-run with unreachable servers ---------------------------
out="$(bash "$SCRIPT_DIR/pg_drop_users.sh" --conf "$TMP/pg_drop_users.conf" \
    --servers-file "$TMP/servers.txt" -u alice --all-dbs --dry-run \
    --log "$TMP/run5.log" --csv "$TMP/run5.csv" 2>&1)" || fail "--all-dbs --dry-run exited non-zero"
echo "$out" | grep -q "UNREACHABLE" || fail "--all-dbs dry-run did not report UNREACHABLE"
grep -q "owned_databases" "$TMP/run5.csv" || fail "CSV header has no owned_databases column"
pass "--all-dbs --dry-run with unreachable servers"

# --- --exclude-users / --exclude-servers filter before any connection -----
out="$(bash "$SCRIPT_DIR/pg_drop_users.sh" --conf "$TMP/pg_drop_users.conf" \
    --servers-file "$TMP/servers.txt" -u alice,bob --exclude-users bob \
    --exclude-servers nonexistent-aurora-2.invalid:5434 --dry-run \
    --log "$TMP/run6.log" --csv "$TMP/run6.csv" 2>&1)" || fail "--exclude-* --dry-run exited non-zero"
echo "$out" | grep -q "Target users    : alice" || fail "--exclude-users did not remove bob"
echo "$out" | grep -q "Servers to scan : 1" || fail "--exclude-servers did not remove a server"
pass "--exclude-users / --exclude-servers filter the run"

# --- fake psql + fake sendmail: per-item approval, --all-dbs, email -------
# A stub psql pretends one server is online, with databases postgres
# and appdb, and that every target role exists (1 owned object in
# postgres, 2 in appdb). A stub sendmail captures the MIME message.
mkdir -p "$TMP/bin"
cat > "$TMP/bin/psql" <<'EOS'
#!/usr/bin/env bash
# Fake psql for tests. Parses -d <db> and -c <sql>, answers from $sql.
db="postgres"; sql=""; prev=""
for a in "$@"; do
    if [[ "$prev" == "-d" ]]; then db="$a"; fi
    if [[ "$prev" == "-c" ]]; then sql="$a"; fi
    prev="$a"
done
printf 'psql db=%s sql=%s\n' "$db" "$sql" >> "$FAKE_PSQL_LOG"
if [[ "$sql" == *split_part* ]]; then
    echo "PostgreSQL 16.1"
elif [[ "$sql" == *datname* ]]; then
    printf 'appdb\npostgres\n'
elif [[ "$sql" == *pg_stat_activity* ]]; then
    echo "f|0|1"
elif [[ "$sql" == *"count(*) FROM pg_roles"* ]]; then
    echo "0"
elif [[ "$sql" == *"DROP ROLE"* ]]; then
    echo "DROP ROLE"
elif [[ "$sql" == *"REASSIGN OWNED"* || "$sql" == *"DROP OWNED"* ]]; then
    :
elif [[ "$db" == "appdb" ]]; then
    echo "2"
else
    echo "1"
fi
exit 0
EOS
cat > "$TMP/bin/sendmail" <<'EOS'
#!/usr/bin/env bash
printf 'sendmail args: %s\n' "$*" >> "$FAKE_SENDMAIL_LOG"
cat > "$FAKE_SENDMAIL_OUT"
exit 0
EOS
chmod +x "$TMP/bin/psql" "$TMP/bin/sendmail"
cat > "$TMP/fake-servers.txt" <<'EOF'
fakehost.invalid
EOF
cat > "$TMP/fake.conf" <<'EOF'
admin_user = postgres
database = postgres
default_ports = 5432,5434
connect_timeout = 2
sslmode = require
protected_roles = postgres,rdsadmin,rds_superuser,cloudsqladmin,pg_*
email_to = dba-team@example.com
email_from = pg-drop-users@example.com
mail_cmd = sendmail
sendmail_path = __SENDMAIL__
EOF
sed -i "s|__SENDMAIL__|$TMP/bin/sendmail|" "$TMP/fake.conf"
export FAKE_PSQL_LOG="$TMP/psql.log"
export FAKE_SENDMAIL_LOG="$TMP/sendmail.log"
export FAKE_SENDMAIL_OUT="$TMP/email.txt"
export PATH="$TMP/bin:$PATH"
: > "$TMP/psql.log"
printf 'y\nn\n' | bash "$SCRIPT_DIR/pg_drop_users.sh" --conf "$TMP/fake.conf" \
    --servers-file "$TMP/fake-servers.txt" -u alice,bob --all-dbs \
    --log "$TMP/fake.log" --csv "$TMP/fake.csv" > "$TMP/fake.out" 2>&1 \
    || fail "fake end-to-end run exited non-zero"
grep -q "DROPPED" "$TMP/fake.out" || fail "fake run did not drop the approved role"
grep -q "Skipped" "$TMP/fake.out" || fail "fake run did not skip the declined role"
grep -q "DROP ROLE" "$TMP/psql.log" || fail "fake psql never saw DROP ROLE"
# alice: 1 owned in postgres + 2 in appdb = 3, with the per-DB breakdown.
grep -q "alice" "$TMP/fake.csv" || fail "CSV has no alice row"
grep "alice" "$TMP/fake.csv" | grep -q "appdb:2" || fail "CSV has no appdb:2 owned breakdown for alice"
grep "alice" "$TMP/fake.csv" | grep -q ",3," || fail "CSV owned total for alice is not 3 (1 + 2 across DBs)"
# sendmail got a MIME message with a per-server table and both attachments.
test -f "$TMP/email.txt" || fail "fake sendmail received no email"
grep -q "To: dba-team@example.com" "$TMP/email.txt" || fail "email has no To header"
grep -q "multipart/mixed" "$TMP/email.txt" || fail "email is not MIME multipart"
grep -q 'filename="fake.csv"' "$TMP/email.txt" || fail "email has no CSV attachment"
grep -q 'filename="fake.log"' "$TMP/email.txt" || fail "email has no log attachment"
grep -q "DROPPED" "$TMP/email.txt" || fail "email body has no per-user result table"
grep -q "fakehost.invalid" "$TMP/email.txt" || fail "email body has no per-server row"
pass "fake psql + sendmail: per-item approval, --all-dbs owned count, MIME email with attachments"

# --- declining every candidate drops nothing and sends no email -----------
export FAKE_SENDMAIL_OUT="$TMP/email2.txt"
rm -f "$TMP/email2.txt"
printf 'n\nn\n' | bash "$SCRIPT_DIR/pg_drop_users.sh" --conf "$TMP/fake.conf" \
    --servers-file "$TMP/fake-servers.txt" -u alice,bob --all-dbs \
    --log "$TMP/fake2.log" --csv "$TMP/fake2.csv" > "$TMP/fake2.out" 2>&1 \
    || fail "decline-all run exited non-zero"
grep -q "No roles were approved" "$TMP/fake2.out" || fail "decline-all run did not report no approvals"
test ! -f "$TMP/email2.txt" || fail "decline-all run sent an email"
pass "declining every candidate drops nothing and sends no email"

# --- auto transport: mailx is picked when both mailx and sendmail exist --
cat > "$TMP/bin/mailx" <<'EOS'
#!/usr/bin/env bash
printf 'mailx args: %s\n' "$*" >> "$FAKE_MAILX_LOG"
cat > "$FAKE_MAILX_OUT"
exit 0
EOS
chmod +x "$TMP/bin/mailx"
sed 's/^mail_cmd = sendmail$/mail_cmd = auto/' "$TMP/fake.conf" > "$TMP/fake-auto.conf"
export FAKE_MAILX_LOG="$TMP/mailx.log"
export FAKE_MAILX_OUT="$TMP/mailx.txt"
export FAKE_SENDMAIL_OUT="$TMP/email3.txt"
rm -f "$TMP/mailx.txt" "$TMP/email3.txt"
: > "$TMP/psql.log"
printf 'y\n' | bash "$SCRIPT_DIR/pg_drop_users.sh" --conf "$TMP/fake-auto.conf" \
    --servers-file "$TMP/fake-servers.txt" -u alice --all-dbs \
    --log "$TMP/fake3.log" --csv "$TMP/fake3.csv" > "$TMP/fake3.out" 2>&1 \
    || fail "auto-transport run exited non-zero"
test -f "$TMP/mailx.txt" || fail "auto transport did not use mailx"
test ! -f "$TMP/email3.txt" || fail "auto transport used sendmail instead of mailx"
grep -q "via mailx" "$TMP/fake3.log" || fail "log does not say the email went via mailx"
pass "auto transport picks mailx when both mailx and sendmail are present"

# --- --no-email: drop happens, no email is sent ---------------------------
export FAKE_SENDMAIL_OUT="$TMP/email4.txt"
rm -f "$TMP/email4.txt"
printf 'y\n' | bash "$SCRIPT_DIR/pg_drop_users.sh" --conf "$TMP/fake.conf" \
    --servers-file "$TMP/fake-servers.txt" -u alice --all-dbs --no-email \
    --log "$TMP/fake4.log" --csv "$TMP/fake4.csv" > "$TMP/fake4.out" 2>&1 \
    || fail "--no-email run exited non-zero"
grep -q "DROPPED" "$TMP/fake4.out" || fail "--no-email run did not drop the role"
grep -q "EMAIL skipped: --no-email" "$TMP/fake4.log" || fail "log does not record --no-email"
test ! -f "$TMP/email4.txt" || fail "--no-email run sent an email"
pass "--no-email drops the role and sends no email"

# --- empty email_to on a real run: refuse before any drop -----------------
sed 's/^email_to = dba-team@example.com$/email_to =/' "$TMP/fake.conf" > "$TMP/noemail.conf"
: > "$TMP/psql.log"
if printf 'y\n' | bash "$SCRIPT_DIR/pg_drop_users.sh" --conf "$TMP/noemail.conf" \
    --servers-file "$TMP/fake-servers.txt" -u alice --all-dbs \
    --log "$TMP/fake5.log" --csv "$TMP/fake5.csv" > "$TMP/fake5.out" 2>&1; then
    fail "empty email_to on a real run was accepted"
fi
grep -q "email_to is empty" "$TMP/fake5.out" || fail "empty email_to error does not mention email_to"
grep -q "DROP ROLE" "$TMP/psql.log" && fail "empty email_to run dropped a role before refusing"
pass "empty email_to on a real run refuses before any drop"

# --- shellcheck, if available ---------------------------------------------
if command -v shellcheck >/dev/null 2>&1; then
    shellcheck -S warning "$SCRIPT_DIR/pg_drop_users.sh" || fail "shellcheck"
    pass "shellcheck"
else
    printf 'SKIP: shellcheck not installed locally (CI runs it)\n'
fi

printf '\nAll smoke tests passed.\n'
