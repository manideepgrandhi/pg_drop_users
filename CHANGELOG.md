# Changelog

## v1.1.1 — automatic mail transport, email on every run, --no-email

- `mail_cmd` now defaults to `auto`: the script picks `mailx` if
  it is in PATH, else `sendmail`. You do not need to pass
  `--mail-cmd` or set `mail_cmd`, even when both are installed.
  `--mail-cmd mailx` / `sendmail` still force one for a run.
- Every run that is not a `--dry-run` now sends the email summary.
  The only way to skip it is `--no-email`. If `email_to` is empty
  and neither `--no-email` nor `--dry-run` is given, the script
  refuses to run at all, before asking for a password or dropping
  anything, so a drop never happens without its email trail.
- README examples updated for the new features: all-database scan
  with per-item approval and exclusions (use case 8), skipping
  the email with `--no-email` (use case 9), and per-item approval
  in practice (use case 10).

## v1.1.0 — all-database scan, per-item approval, better email, sendmail

- `--all-dbs` (conf `all_databases`): owned objects are now counted
  in every connectable database on each server, not just the
  maintenance database. Owned objects now count tables/views,
  schemas, and types. The per-database breakdown is in the report
  notes and in a new `owned_databases` CSV column. `--reassign-to`
  also runs in every database. URI entries are scanned in the
  maintenance database only, and the log says so.
- Approval is now per candidate by default: `y` to drop that
  server x user, anything else to skip it, `a` to approve the rest,
  `q` to abort. `--approve-all` restores the old gate (type `DROP`
  once for all candidates). `--yes` is unchanged.
- `--exclude-users` / `--exclude-servers` (conf `exclude_users` /
  `exclude_servers`): skip a role or a server even if it is listed.
- Better email: the body now has a per-server / per-user table, and
  the audit log and CSV are attached instead of inlining the full
  log in the body.
- sendmail support: `mail_cmd` in the conf (or `--mail-cmd`) can be
  `mailx` (default), `sendmail` (via `sendmail_path`, default
  `/usr/sbin/sendmail`, MIME multipart with base64 attachments),
  or `auto` (mailx if present, else sendmail).

## v1.0.2 — example use cases and CI fix

- Added "Example use cases" to the README: leaver cleanup,
  check-only audit, one-off CLI drop, non-default port, role
  with owned objects / active sessions, automated `--yes` run,
  and real lists kept outside the repo.
- CI fix: run scripts via `bash` (GitHub web upload strips the
  executable bit, so direct execution failed with exit 126 in
  run 49942007386), and ensure the `psql` client is installed
  in CI before the smoke tests.

## v1.0.1 — no more .example files

- Renamed `servers.txt.example` to `servers.txt` and
  `users.txt.example` to `users.txt` — edit them in place, no copy
  step. They hold fake placeholder values only; for real runs use
  a separate file outside the repo with `--servers-file` /
  `--users-file`, or `-s` / `-u`. `pg_drop_users.conf` was already
  named without `.example` and is unchanged.

## v1.0.0 — initial release

- Drop multiple PostgreSQL / Aurora roles across multiple servers.
- Phase 1 existence report (exists / not found / blocked, superuser,
  active sessions, owned objects) and Phase 2 approval gate (type `DROP`).
- Separate `pg_drop_users.conf`, auto-picked `servers.txt` / `users.txt`,
  CLI users (`-u` comma-separated and repeatable, `-U` file).
- Port fallback: try 5432 then 5434 when no port is given; explicit
  `host:port`, `--port`, and `--ports` override.
- Passwords from `PGPASSWORD`, `--ask-password`, or `~/.pgpass`; never
  logged or put on the command line.
- Protected roles never dropped; `--terminate-sessions`,
  `--reassign-to`, `--dry-run`, audit log, CSV summary, and email
  summary via `mailx`.
