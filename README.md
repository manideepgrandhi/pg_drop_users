# pg_drop_users

Drop multiple PostgreSQL / Aurora roles across multiple servers, with an
existence report first, an explicit approval gate, verification afterwards,
and an email summary.

This is a destructive tool by design. It never drops anything without
showing you the report first and asking you to type `DROP`.

## Quick start

```bash
git clone https://github.com/manideepgrandhi/pg_drop_users.git
cd pg_drop_users
chmod +x pg_drop_users.sh

# 1. Copy the examples and edit them (real lists are git-ignored).
cp servers.txt.example servers.txt
cp users.txt.example users.txt
# edit servers.txt, users.txt, and pg_drop_users.conf

# 2. Check the plan without changing anything.
./pg_drop_users.sh --dry-run

# 3. Run it for real, with a password prompt.
./pg_drop_users.sh --ask-password
```

## How it works

1. **Phase 1 — scan.** For each server, connect and check each target
   role in `pg_roles`: exists / not found, superuser, active sessions,
   and owned-object count. Unreachable servers are reported, not fatal.
2. **Phase 2 — report and approval.** A table of every server × user is
   printed. Nothing is dropped unless you type `DROP` exactly at the
   prompt. `--dry-run` stops here.
3. **Phase 3 — drop.** Approved, existing, non-protected roles only.
   `DROP ROLE` uses psql's quoted-identifier substitution, never raw
   text interpolation.
4. **Phase 4 — verify and report.** Each role is re-queried in
   `pg_roles`. A timestamped audit log and CSV summary are written,
   and an email summary is sent — even on partial failure.

## Files

| File | Purpose |
| --- | --- |
| `pg_drop_users.sh` | The script. `chmod +x` after cloning. |
| `pg_drop_users.conf` | Separate settings file (see below). |
| `servers.txt` | Your servers, auto-picked. Not committed — see `.gitignore`. |
| `users.txt` | Your roles, auto-picked unless `-u` / `-U` is given. Not committed. |
| `servers.txt.example`, `users.txt.example` | Safe examples with fake values only. |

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
- `servers_file`, `users_file` — used only when no CLI input is given
- `email_to`, `email_from`, `mail_cmd` — email summary settings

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
- `--dry-run` makes no changes and sends no email.
- `-y` / `--yes` skips the approval prompt — use it only for reviewed,
  automated runs.
- Exit code is `0` only when every drop was verified gone; partial
  failures exit non-zero and are still emailed.

## Email

`mailx` sends a summary to `email_to` in the conf, with the run status
(`SUCCESS` / `PARTIAL` / `FAILED`) in the subject. The body includes
the counts and the log / CSV paths, and the full log. If `email_to` is
empty, or `mailx` is missing, a warning is printed and logged — the
drop result is not hidden.

## Options

See `./pg_drop_users.sh --help` for the full list, including `--conf`,
`--sslmode`, `--timeout`, `--log`, and `--csv`.

## Testing

```bash
bash -n pg_drop_users.sh
./tests/test_dry_run.sh
```

The test uses unreachable fake servers, so it needs no real database.
It checks `--help`, conf loading, CLI user parsing, port-fallback
reporting, and that a password is never echoed in the log. CI runs
`shellcheck` and `bash -n` on every push.

## License

MIT. See `LICENSE`.
