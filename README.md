# pg_drop_users

Drop multiple PostgreSQL / Aurora roles across multiple servers, with an
existence report first, an explicit approval gate, verification afterwards,
and an email summary.

This is a destructive tool by design. It never drops anything without
showing you the report first and asking you to approve each
candidate — or, with `--approve-all`, to type `DROP` once for all
of them.

## Quick start

```bash
git clone https://github.com/manideepgrandhi/pg_drop_users.git
cd pg_drop_users
chmod +x pg_drop_users.sh

# 1. Edit the files in place - no copy step.
# edit servers.txt, users.txt, and pg_drop_users.conf
# servers.txt / users.txt in the repo hold fake placeholder values
# only. For real runs, use a separate file outside the repo with
# --servers-file / --users-file, or -s / -u on the command line.

# 2. Check the plan without changing anything.
./pg_drop_users.sh --dry-run

# 3. Run it for real, with a password prompt.
./pg_drop_users.sh --ask-password
```

## How it works

1. **Phase 1 — scan.** For each server, connect and check each target
   role in `pg_roles`: exists / not found, superuser, active sessions,
   and owned-object count (tables/views, schemas, and types).
   Unreachable servers are reported, not fatal. With `--all-dbs`,
   owned objects are counted in every database on the server, not
   just the one you connect to, and the per-database breakdown is
   shown in the report and CSV.
2. **Phase 2 — report and approval.** A table of every server × user is
   printed. Nothing is dropped unless you approve it: by default one
   candidate at a time (`y` to drop, anything else to skip, `a` to
   approve the rest, `q` to abort). `--approve-all` restores the old
   gate — type `DROP` once to approve every candidate.
   `--dry-run` stops here.
3. **Phase 3 — drop.** Approved, existing, non-protected roles only.
   `DROP ROLE` uses psql's quoted-identifier substitution, never raw
   text interpolation.
4. **Phase 4 — verify and report.** Each role is re-queried in
   `pg_roles`. A timestamped audit log and CSV summary are written,
   and an email summary is sent on every run that is not a
   `--dry-run` — unless `--no-email` is passed.

## Files

| File | Purpose |
| --- | --- |
| `pg_drop_users.sh` | The script. `chmod +x` after cloning. |
| `pg_drop_users.conf` | Separate settings file (see below). |
| `servers.txt` | Your servers, auto-picked. Tracked template with fake values only — do not commit real hosts; use `--servers-file` with a file outside the repo for real runs. |
| `users.txt` | Your roles, auto-picked unless `-u` / `-U` is given. Tracked template with fake values only — do not commit real roles; use `--users-file` for real runs. |

## Configuration — `pg_drop_users.conf`

`key = value`, read as text, never executed. CLI options override it
for one run. Copy the template and edit it; it contains no passwords.

- `admin_user` — login used to connect (default `postgres`)
- `database` — database to connect to (default `postgres`)
- `default_ports` — ports tried in order when no port is given
  (default `5432,5434`)
- `connect_timeout` — seconds (default `5`)
- `sslmode` — libpq sslmode (default `require`)
- `protected_roles` — never dropped (default
  `postgres,rdsadmin,rds_superuser,cloudsqladmin,pg_*`)
- `all_databases` — scan every database for owned objects (default
  `false`); CLI: `--all-dbs`
- `exclude_users`, `exclude_servers` — skip these even if listed
  (default empty); CLI: `--exclude-users` / `--exclude-servers`
- `servers_file`, `users_file` — used only when no CLI input is given
- `email_to`, `email_from`, `mail_cmd`, `sendmail_path` — email
  summary settings; `mail_cmd` is `mailx`, `sendmail`, or `auto`
  (default `auto` — picks `mailx` if present, else `sendmail`)

## Servers

One per line in `servers.txt`, `#` comments and blank lines ignored.
Auto-picked from the script folder first, then the current directory.

```text
aurora-prd.cluster-xxxx.us-east-1.rds.amazonaws.com
aurora-stg.cluster-yyyy.us-east-1.rds.amazonaws.com:5434
postgres://aurora-dev.cluster-zzzz.us-east-1.rds.amazonaws.com:5432/postgres
```

Overrides: `-s db1,db2:5434` or `-S other-servers.txt`.

## Ports

- No port in the entry and no `--port`: try **5432, then 5434**, in
  order. The first successful connection wins and is used for every
  later query and drop on that server. The actual `host:port` is shown
  in the report, log, CSV, and email.
- Explicit `host:port`, a URI, or `--port 5433`: use only that port.
- `--ports 5432,5434,5435`: override the try-list for one run.
- If every tried port fails, the server is `UNREACHABLE` and the run
  continues with the other servers.

Note: `.pgpass` entries are per-port, so a host on 5434 needs its own
line. `PGPASSWORD` and `--ask-password` work for any port.

## Users

```bash
./pg_drop_users.sh -u alice,bob --dry-run
./pg_drop_users.sh -u alice -u bob,carol --ask-password
./pg_drop_users.sh -u alice --users-file extra-users.txt
```

- No `-u` / `-U`: auto-pick `users.txt` from the script folder.
- `-u` or `-U` given: use only what you passed; the auto-picked
  `users.txt` is ignored.
- `-u` + `-U` together: merged, trimmed, deduped, order preserved.
- Role names are validated before any server is touched
  (`^[A-Za-z_][A-Za-z0-9_$]*$`); anything else is rejected.
- `--exclude-users` / `--exclude-servers` skip a role or a server
  even if it is in the list — useful for holding one cluster back
  from a run without editing the files.

## All databases

By default the owned-object count is for the maintenance database
only. That can miss objects a role owns in another database, which
would then block the drop. `--all-dbs` lists every connectable
database on each server (except `template0` / `template1`) and
counts owned objects in each of them. The total is shown in the
report, and the per-database breakdown (`appdb:2;reporting:1`) is
in the notes and in the `owned_databases` CSV column. With
`--reassign-to`, the reassignment also runs in every database.

```bash
./pg_drop_users.sh -u alice --all-dbs --dry-run
```

This does not work for `postgres://` URI entries — a URI pins the
database, so those servers are scanned in the maintenance database
only, and the log says so.

## Passwords

In order:

1. `PGPASSWORD` environment variable, if set.
2. `--ask-password` — prompt once with `read -s`, held in memory only.
3. `~/.pgpass` or other standard libpq defaults.

A password is never put on the command line, never printed, and never
written to the log or CSV. If you use `--ask-password`, it is unset on
exit. Never put a password in the conf file, `servers.txt`, or `users.txt`.

## Safety

- Protected roles (`postgres`, `rdsadmin`, `rds_superuser`,
  `cloudsqladmin`, `pg_*`) are shown as `BLOCKED` and never dropped.
- Roles that do not exist are `NOT FOUND` — nothing to drop, no error.
- `--terminate-sessions` terminates a target role's active sessions
  before dropping it.
- `--reassign-to ROLE` runs `REASSIGN OWNED ... TO ROLE` and
  `DROP OWNED` before the drop, so owned objects do not block it.
  With `--all-dbs` it runs in every database on the server.
- Approval is per candidate by default: you are asked about each
  server × user in turn (`y` / skip / `a` for the rest / `q` to
  abort). `--approve-all` types `DROP` once for all of them.
- `--dry-run` makes no changes and sends no email.
- `-y` / `--yes` skips the approval prompt — use it only for reviewed,
  automated runs.
- Exit code is `0` only when every drop was verified gone; partial
  failures exit non-zero and are still emailed.

## Email

Every run that is not a `--dry-run` sends a summary email to
`email_to` in the conf, with the run status (`SUCCESS` / `PARTIAL` /
`FAILED`) in the subject. You do not need to pass any mail option:
the transport is picked automatically — `mailx` if it is in PATH,
else `sendmail` (`mail_cmd = auto` in the conf, the default). If
both are installed, `mailx` is used. To force one, set `mail_cmd`
to `mailx` or `sendmail` in the conf, or pass `--mail-cmd` for one
run.

The body has the counts and a per-server / per-user table (dropped,
verified gone, still present, blocked, not found, not approved).
The audit log and CSV summary are attached — the full log is no
longer inlined in the body.

The only way to skip the email is `--no-email`:

```bash
./pg_drop_users.sh -u alice --no-email --ask-password
```

If `email_to` is empty and you did not pass `--no-email` or
`--dry-run`, the script refuses to run at all — before asking for
a password or dropping anything — so a drop never happens without
its email trail. If neither `mailx` nor `sendmail` is found, a
warning is printed and logged, and the run still exits with the
drop result — the drop is not hidden.

## Example use cases

### 1. Leaver cleanup — drop ex-employees from every cluster
The main use case. Put the clusters in `servers.txt` and the
leavers in `users.txt`, check the report, then drop them all in
one run.

```bash
./pg_drop_users.sh --dry-run          # check who exists where first
./pg_drop_users.sh --ask-password     # type DROP at the prompt to proceed
```

### 2. Check-only audit before a change window
Find out who exists where, without dropping anything or sending
an email. Good for attaching to a change ticket.

```bash
./pg_drop_users.sh --dry-run --log audit-2026-12-17.log --csv audit-2026-12-17.csv
```

### 3. One-off drop — one user, one server, no files
No need to edit any list. Pass both on the command line.

```bash
./pg_drop_users.sh -s aurora-prd.cluster-xxxx.us-east-1.rds.amazonaws.com \
  -u alice --ask-password
```

### 4. Cluster on a non-default port
A host with no port is tried on 5432, then 5434. If you know the
port, say so — it is used for that server only.

```bash
./pg_drop_users.sh -s aurora-stg.cluster-yyyy.us-east-1.rds.amazonaws.com:5434 \
  -u bob --dry-run
./pg_drop_users.sh -u bob --port 5434
```

### 5. Role owns objects or has active sessions
A plain `DROP ROLE` fails if the role owns objects or is logged
in. Reassign its objects first, and terminate its sessions.

```bash
./pg_drop_users.sh -u alice --reassign-to dba_archive \
  --terminate-sessions --ask-password
```

### 6. Automated run after a review
For a scheduled or reviewed run, skip the interactive prompt,
but keep the audit trail. Only use `--yes` after a `--dry-run`
review — the drop is still verified afterwards and emailed.

```bash
./pg_drop_users.sh --yes --log /var/log/pg_drop_users.log \
  --csv /var/log/pg_drop_users.csv
```

### 7. Real lists kept outside the repo
`servers.txt` / `users.txt` in the repo hold fake values only.
For real runs, keep the real lists outside the repo and point
the script at them, so real hosts and roles are never committed.

```bash
./pg_drop_users.sh --servers-file /home/dba/real-servers.txt \
  --users-file /home/dba/leavers.txt --ask-password
```

### 8. All databases, one user held back, email automatic
Check owned objects in every database, skip one leaver for now,
and let the script pick the mail transport itself — no mail
option needed, even when both `mailx` and `sendmail` are
installed. The email is sent automatically at the end of the run.

```bash
./pg_drop_users.sh -u alice,bob,carol --exclude-users carol \
  --all-dbs --dry-run
./pg_drop_users.sh -u alice,bob --exclude-users carol \
  --all-dbs --ask-password
```

At each prompt, answer `y` for the rows you want dropped and
anything else to skip that row; `a` approves the rest, `q` aborts.
To force sendmail for one run instead of the automatic pick:
`--mail-cmd sendmail`.

### 9. Skip the email for one run
The email is on by default on every real run. The only way to
skip it is `--no-email` — for example a test run on a scratch
cluster where nobody needs the summary.

```bash
./pg_drop_users.sh -u alice --no-email --ask-password
```

If `email_to` is empty in the conf and you did not pass
`--no-email`, the script refuses to run for real, before any
drop.

### 10. Per-item approval in practice
Approve each candidate on its own, instead of approving them
all at once. This is the default — no flag needed.

```bash
./pg_drop_users.sh -u alice,bob --all-dbs --ask-password
# Drop alice on aurora-prd ... ? [y/N/a/q] y
# Drop bob   on aurora-prd ... ? [y/N/a/q] n   <- bob is skipped
```

To go back to the old behaviour — type `DROP` once for every
candidate — use `--approve-all`. For a reviewed, automated run,
use `--yes` instead, which skips prompting entirely.

## Options

See `./pg_drop_users.sh --help` for the full list, including `--conf`,
`--sslmode`, `--timeout`, `--log`, `--csv`, `--all-dbs`,
`--exclude-users`, `--exclude-servers`, `--approve-all`, `--no-email`,
and `--mail-cmd` / `--sendmail-path`.

## Testing

```bash
bash -n pg_drop_users.sh
bash ./tests/test_dry_run.sh
```

The test uses unreachable fake servers, so it needs no real database.
It checks `--help`, conf loading, CLI user parsing, port-fallback
reporting, and that a password is never echoed in the log. CI runs
`shellcheck` and `bash -n` on every push.

## License

MIT. See `LICENSE`.
