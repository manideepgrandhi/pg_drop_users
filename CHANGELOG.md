# Changelog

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
