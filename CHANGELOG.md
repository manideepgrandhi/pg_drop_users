# Changelog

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
