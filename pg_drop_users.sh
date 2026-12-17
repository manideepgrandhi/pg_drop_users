#!/usr/bin/env bash
#
# pg_drop_users.sh
#
# Drop multiple PostgreSQL / Aurora roles across multiple servers.
#
# Flow:
#   Phase 1 - scan servers, check connectivity and role existence
#   Phase 2 - pre-deletion report, then an explicit approval gate
#   Phase 3 - drop the approved roles
#   Phase 4 - verify each drop, write an audit log / CSV, email a summary
#
# Passwords are never stored in the conf file, never put on the command
# line, and never printed or logged. They come from, in order:
#   1. the PGPASSWORD environment variable, if set
#   2. --ask-password (prompted once, held in memory for this run only)
#   3. ~/.pgpass / other standard libpq defaults
#
# See README.md and pg_drop_users.conf for the full reference.
# After cloning, run:  chmod +x pg_drop_users.sh
#

set -euo pipefail

SCRIPT_NAME="$(basename "$0")"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ---------------------------------------------------------------------------
# Defaults (conf file values override these; CLI options override conf)
# ---------------------------------------------------------------------------
DEFAULT_PORTS="5432,5434"
DEFAULT_DB="postgres"
DEFAULT_ADMIN_USER="${PGUSER:-postgres}"
DEFAULT_TIMEOUT="5"
DEFAULT_SSLMODE="require"
DEFAULT_PROTECTED="postgres,rdsadmin,rds_superuser,cloudsqladmin,pg_*"

ADMIN_USER="$DEFAULT_ADMIN_USER"
DATABASE="$DEFAULT_DB"
DEFAULT_PORTS_CFG="$DEFAULT_PORTS"
CONNECT_TIMEOUT="$DEFAULT_TIMEOUT"
SSLMODE="$DEFAULT_SSLMODE"
PROTECTED_ROLES="$DEFAULT_PROTECTED"
EMAIL_TO=""
EMAIL_FROM=""
MAIL_CMD="auto"
SENDMAIL_PATH="/usr/sbin/sendmail"
ALL_DBS=false
EXCLUDE_USERS_CFG=""
EXCLUDE_SERVERS_CFG=""
SERVERS_FILE_CFG=""
USERS_FILE_CFG=""

CONF_FILE=""
CONF_FILE_SET=false
SERVERS_ARG=""
SERVERS_FILE=""
USERS_ARG=""
USERS_FILE=""
PORT_ARG=""
PORTS_ARG=""
REASSIGN_TO=""
LOG_FILE=""
CSV_FILE=""
DRY_RUN=false
TERMINATE_SESSIONS=false
ASK_PASSWORD=false
AUTO_YES=false
APPROVE_ALL=false
NO_EMAIL=false
ALL_DBS_SET=false
MAIL_CMD_SET=false
SENDMAIL_PATH_SET=false
EXCLUDE_USERS_ARG=""
EXCLUDE_SERVERS_ARG=""
PROMPTED_PASSWORD=false

RUN_ID="$(date -u '+%Y%m%d_%H%M%S')"
: "${LOG_FILE:=}"
: "${CSV_FILE:=}"

# Colours (disabled automatically if not a TTY)
if [[ -t 1 ]]; then
    RED='\033[0;31m'
    GREEN='\033[0;32m'
    YELLOW='\033[1;33m'
    BOLD='\033[1m'
    NC='\033[0m'
else
    RED=''
    GREEN=''
    YELLOW=''
    BOLD=''
    NC=''
fi

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
usage() {
    cat <<EOF
Usage: $SCRIPT_NAME [OPTIONS]

Drop multiple PostgreSQL / Aurora roles across multiple servers, with an
existence report, an explicit approval gate, verification, and an email summary.

Server selection:
  -s, --servers LIST         Comma-separated servers (host, host:port, or postgres:// URI)
  -S, --servers-file FILE    File with one server per line (# comments ignored)
                             Default: servers.txt, auto-picked from the script
                             folder, then the current directory

User selection:
  -u, --users LIST           Comma-separated roles to drop (repeatable:
                             -u alice -u bob,carol)
  -U, --users-file FILE      File with one role per line
                             Default: users.txt, auto-picked as above, but
                             only when no -u / -U is given
      --exclude-users LIST   Comma-separated roles to skip (never dropped)
      --exclude-servers LIST Comma-separated servers to skip (exact match)
      --all-dbs              Also scan every database on each server for
                             owned objects, not just the maintenance DB

Connection:
  -a, --admin-user USER      Admin role used to connect (default: \$PGUSER or 'postgres')
  -d, --database DB          Database to connect to (default: 'postgres')
  -p, --port PORT            Single port for every server without an explicit
                             port (default: try 5432, then 5434)
      --ports LIST           Comma-separated ports to try, in order
                             (default: 5432,5434 from the conf file)
  -t, --timeout SECONDS      Connection timeout in seconds (default: 5)
      --sslmode MODE         libpq sslmode (default: require)
      --conf FILE            Conf file (default: pg_drop_users.conf next
                             to the script, then in the current directory)

Authentication:
      --ask-password         Prompt once for the password (read -s). It is
                             held in memory only, never printed or logged.
                             Otherwise PGPASSWORD, then ~/.pgpass, are used.

Safety & execution:
      --dry-run              Scan and show the deletion plan only; no changes,
                             no approval prompt, no email
      --terminate-sessions   Terminate active sessions for target roles first
      --reassign-to ROLE     REASSIGN OWNED to ROLE and DROP OWNED first
                             (in every database, with --all-dbs)
      --approve-all          Approve every candidate with one typed DROP,
                             instead of approving each one separately
  -y, --yes                  Skip the interactive approval prompt (use only
                             for reviewed, automated runs)
      --mail-cmd CMD         mailx | sendmail | auto (default: auto -
                             picks mailx if present, else sendmail)
      --sendmail-path PATH   sendmail binary (default: /usr/sbin/sendmail)
      --no-email             Do not send the email summary (default: send
                             it on every run that is not a dry-run)
  -l, --log FILE             Audit log file (default: pg_drop_users_<ts>.log)
      --csv FILE             CSV summary (default: pg_drop_users_<ts>.csv)
  -h, --help                 Show this help and exit

Examples:
  $SCRIPT_NAME -u alice,bob --dry-run
  $SCRIPT_NAME -u alice -u bob,carol --ask-password
  $SCRIPT_NAME -S servers.txt -U users.txt --reassign-to dba_archive
  $SCRIPT_NAME -s db1.example.com,db2.example.com:5434 -u alice --port 5434
  $SCRIPT_NAME -u alice --all-dbs --dry-run
  $SCRIPT_NAME -u alice,bob --exclude-users bob
  $SCRIPT_NAME -u alice --no-email --dry-run
EOF
}

die() {
    printf '%sError:%s %s\n' "$RED" "$NC" "$1" >&2
    exit 1
}

log_msg() {
    local msg="$1"
    if [[ -n "${LOG_FILE:-}" ]]; then
        printf '[%s] %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$msg" >> "$LOG_FILE"
    fi
}

trim() {
    local var="$1"
    var="${var#"${var%%[![:space:]]*}"}"
    var="${var%"${var##*[![:space:]]}"}"
    printf '%s' "$var"
}

# Strip a trailing " # comment" from a conf value.
strip_inline_comment() {
    local var="$1"
    var="${var%% #*}"
    printf '%s' "$(trim "$var")"
}

cleanup() {
    if [[ "$PROMPTED_PASSWORD" == true ]]; then
        unset PGPASSWORD || true
    fi
}
trap cleanup EXIT

# ---------------------------------------------------------------------------
# Conf file: key = value, read as text, never executed
# ---------------------------------------------------------------------------
load_conf() {
    local conf="$1"
    [[ -f "$conf" ]] || return 0
    printf 'Using conf file: %s\n' "$conf"
    log_msg "conf=$conf"
    while IFS='=' read -r raw_key raw_value || [[ -n "$raw_key" ]]; do
        local key value
        key="$(trim "${raw_key%%#*}")"
        [[ -z "$key" ]] && continue
        [[ "$key" == \#* ]] && continue
        value="$(strip_inline_comment "${raw_value:-}")"
        case "$key" in
            admin_user)      ADMIN_USER="$value" ;;
            database)        DATABASE="$value" ;;
            default_ports)   DEFAULT_PORTS_CFG="$value" ;;
            connect_timeout) CONNECT_TIMEOUT="$value" ;;
            sslmode)         SSLMODE="$value" ;;
            protected_roles) PROTECTED_ROLES="$value" ;;
            email_to)        EMAIL_TO="$value" ;;
            email_from)      EMAIL_FROM="$value" ;;
            mail_cmd)        MAIL_CMD="$value" ;;
            sendmail_path)   SENDMAIL_PATH="$value" ;;
            all_databases)   [[ "$value" == true ]] && ALL_DBS=true || [[ "$value" == false ]] && ALL_DBS=false ;;
            exclude_users)   EXCLUDE_USERS_CFG="$value" ;;
            exclude_servers) EXCLUDE_SERVERS_CFG="$value" ;;
            servers_file)    SERVERS_FILE_CFG="$value" ;;
            users_file)      USERS_FILE_CFG="$value" ;;
            *) printf '%sWarning:%s unknown conf key ignored: %s\n' "$YELLOW" "$NC" "$key" >&2 ;;
        esac
    done < "$conf" || true
    return 0
}

find_auto_file() {
    # $1 = filename. Script dir first, then current directory.
    local name="$1"
    if [[ -f "$SCRIPT_DIR/$name" ]]; then
        printf '%s' "$SCRIPT_DIR/$name"
    elif [[ -f "./$name" ]]; then
        printf '%s' "./$name"
    fi
}

# ---------------------------------------------------------------------------
# Argument parsing
# ---------------------------------------------------------------------------
if [[ $# -eq 0 ]]; then
    # No arguments: fall through to auto-picked servers.txt / users.txt.
    :
fi

while [[ $# -gt 0 ]]; do
    case "$1" in
        -s|--servers)
            [[ $# -lt 2 ]] && die "Missing value for $1"
            SERVERS_ARG="$2"; shift 2 ;;
        -S|--servers-file)
            [[ $# -lt 2 ]] && die "Missing value for $1"
            SERVERS_FILE="$2"; shift 2 ;;
        -u|--users)
            [[ $# -lt 2 ]] && die "Missing value for $1"
            if [[ -n "$USERS_ARG" ]]; then USERS_ARG="$USERS_ARG,$2"; else USERS_ARG="$2"; fi
            shift 2 ;;
        -U|--users-file)
            [[ $# -lt 2 ]] && die "Missing value for $1"
            USERS_FILE="$2"; shift 2 ;;
        -a|--admin-user)
            [[ $# -lt 2 ]] && die "Missing value for $1"
            ADMIN_USER="$2"; shift 2 ;;
        -d|--database)
            [[ $# -lt 2 ]] && die "Missing value for $1"
            DATABASE="$2"; shift 2 ;;
        -p|--port)
            [[ $# -lt 2 ]] && die "Missing value for $1"
            PORT_ARG="$2"; shift 2 ;;
        --ports)
            [[ $# -lt 2 ]] && die "Missing value for $1"
            PORTS_ARG="$2"; shift 2 ;;
        -t|--timeout)
            [[ $# -lt 2 ]] && die "Missing value for $1"
            CONNECT_TIMEOUT="$2"; shift 2 ;;
        --sslmode)
            [[ $# -lt 2 ]] && die "Missing value for $1"
            SSLMODE="$2"; shift 2 ;;
        --conf)
            [[ $# -lt 2 ]] && die "Missing value for $1"
            CONF_FILE="$2"; CONF_FILE_SET=true; shift 2 ;;
        --reassign-to)
            [[ $# -lt 2 ]] && die "Missing value for $1"
            REASSIGN_TO="$2"; shift 2 ;;
        --all-dbs)       ALL_DBS=true; ALL_DBS_SET=true; shift ;;
        --approve-all)   APPROVE_ALL=true; shift ;;
        --exclude-users)
            [[ $# -lt 2 ]] && die "Missing value for $1"
            EXCLUDE_USERS_ARG="$2"; shift 2 ;;
        --exclude-servers)
            [[ $# -lt 2 ]] && die "Missing value for $1"
            EXCLUDE_SERVERS_ARG="$2"; shift 2 ;;
        --mail-cmd)
            [[ $# -lt 2 ]] && die "Missing value for $1"
            MAIL_CMD="$2"; MAIL_CMD_SET=true; shift 2 ;;
        --no-email)      NO_EMAIL=true; shift ;;
        --sendmail-path)
            [[ $# -lt 2 ]] && die "Missing value for $1"
            SENDMAIL_PATH="$2"; SENDMAIL_PATH_SET=true; shift 2 ;;
        -l|--log)
            [[ $# -lt 2 ]] && die "Missing value for $1"
            LOG_FILE="$2"; shift 2 ;;
        --csv)
            [[ $# -lt 2 ]] && die "Missing value for $1"
            CSV_FILE="$2"; shift 2 ;;
        --dry-run)       DRY_RUN=true; shift ;;
        --terminate-sessions) TERMINATE_SESSIONS=true; shift ;;
        --ask-password)  ASK_PASSWORD=true; shift ;;
        -y|--yes)        AUTO_YES=true; shift ;;
        -h|--help)       usage; exit 0 ;;
        *) die "Unknown option: $1 (use --help for usage)" ;;
    esac
done

# Load conf (CLI values set above win: load_conf only fills the variables
# the CLI did not already change from their defaults is not tracked here,
# so re-apply the CLI overrides after loading - see below).
CLI_ADMIN_USER="$ADMIN_USER"
CLI_DATABASE="$DATABASE"
CLI_TIMEOUT="$CONNECT_TIMEOUT"
CLI_SSLMODE="$SSLMODE"
CLI_ALL_DBS_SET="$ALL_DBS_SET"
CLI_MAIL_CMD="$MAIL_CMD"
CLI_MAIL_CMD_SET="$MAIL_CMD_SET"
CLI_SENDMAIL_PATH="$SENDMAIL_PATH"
CLI_SENDMAIL_PATH_SET="$SENDMAIL_PATH_SET"
CLI_EXCLUDE_USERS="$EXCLUDE_USERS_ARG"
CLI_EXCLUDE_SERVERS="$EXCLUDE_SERVERS_ARG"
if [[ "$CONF_FILE_SET" == true ]]; then
    [[ -f "$CONF_FILE" ]] || die "Conf file not found: $CONF_FILE"
    load_conf "$CONF_FILE"
else
    CONF_FILE="$(find_auto_file "pg_drop_users.conf")"
    if [[ -n "$CONF_FILE" ]]; then
        load_conf "$CONF_FILE"
    else
        printf 'No conf file found; using built-in defaults.\n'
    fi
fi
# Re-apply CLI overrides (they were parsed before the conf was loaded).
ADMIN_USER="$CLI_ADMIN_USER"
DATABASE="$CLI_DATABASE"
CONNECT_TIMEOUT="$CLI_TIMEOUT"
SSLMODE="$CLI_SSLMODE"
# The conf file is the default; a CLI value only wins if it was given.
# (Re-applying the CLI values unconditionally would clobber a conf
# all_databases=true / mail_cmd=sendmail with the built-in defaults.)
if [[ "$CLI_ALL_DBS_SET" == true ]]; then ALL_DBS=true; fi
if [[ "$CLI_MAIL_CMD_SET" == true ]]; then MAIL_CMD="$CLI_MAIL_CMD"; fi
if [[ "$CLI_SENDMAIL_PATH_SET" == true ]]; then SENDMAIL_PATH="$CLI_SENDMAIL_PATH"; fi
[[ -n "$CLI_EXCLUDE_USERS" ]] && EXCLUDE_USERS_ARG="$CLI_EXCLUDE_USERS"
[[ -n "$CLI_EXCLUDE_SERVERS" ]] && EXCLUDE_SERVERS_ARG="$CLI_EXCLUDE_SERVERS"
[[ -z "$EXCLUDE_USERS_ARG" ]] && EXCLUDE_USERS_ARG="$EXCLUDE_USERS_CFG"
[[ -z "$EXCLUDE_SERVERS_ARG" ]] && EXCLUDE_SERVERS_ARG="$EXCLUDE_SERVERS_CFG"
case "$MAIL_CMD" in
    mailx|sendmail|auto) ;;
    *) die "Invalid mail_cmd: '$MAIL_CMD' (allowed: mailx, sendmail, auto)" ;;
esac
if [[ -n "$PORT_ARG" ]]; then
    DEFAULT_PORTS_CFG="$PORT_ARG"
elif [[ -n "$PORTS_ARG" ]]; then
    DEFAULT_PORTS_CFG="$PORTS_ARG"
fi

# Default log / CSV files, in the current directory.
if [[ -z "$LOG_FILE" ]]; then LOG_FILE="pg_drop_users_${RUN_ID}.log"; fi
if [[ -z "$CSV_FILE" ]]; then CSV_FILE="pg_drop_users_${RUN_ID}.csv"; fi
touch "$LOG_FILE" 2>/dev/null || die "Cannot write to log file: $LOG_FILE"
touch "$CSV_FILE" 2>/dev/null || die "Cannot write to CSV file: $CSV_FILE"
printf 'server,user,status,superuser,active_sessions,owned_objects,port,notes,owned_databases\n' > "$CSV_FILE"

log_msg "=== Starting pg_drop_users run (dry_run=$DRY_RUN, admin=$ADMIN_USER, db=$DATABASE, ports=$DEFAULT_PORTS_CFG) ==="

# Email is sent on every run that is not a dry-run, unless --no-email
# is given. Fail fast here, before any password prompt or drop, if
# there is nobody to send it to - a silent no-email run would hide
# the audit trail. --dry-run and --no-email are the only exceptions.
if [[ "$DRY_RUN" != true && "$NO_EMAIL" != true && -z "$EMAIL_TO" ]]; then
    log_msg "EMAIL required but email_to is empty"
    die "email_to is empty in the conf file; set email_to, or pass --no-email to skip the email summary"
fi

# ---------------------------------------------------------------------------
# Password: PGPASSWORD env, then --ask-password, then ~/.pgpass / libpq
# ---------------------------------------------------------------------------
if [[ "$ASK_PASSWORD" == true ]]; then
    printf 'Password for %s: ' "$ADMIN_USER"
    IFS= read -r -s PGPASSWORD_INPUT || die "Failed to read password"
    printf '\n'
    [[ -n "$PGPASSWORD_INPUT" ]] || die "Empty password given with --ask-password"
    export PGPASSWORD="$PGPASSWORD_INPUT"
    PGPASSWORD_INPUT=""
    PROMPTED_PASSWORD=true
    log_msg "password source=--ask-password (value not logged)"
elif [[ -n "${PGPASSWORD:-}" ]]; then
    log_msg "password source=PGPASSWORD environment variable (value not logged)"
else
    log_msg "password source=~/.pgpass or libpq defaults (value not logged)"
fi

# ---------------------------------------------------------------------------
# Pre-flight checks and input loading
# ---------------------------------------------------------------------------
command -v psql >/dev/null 2>&1 || die "'psql' client not found in PATH. Install PostgreSQL client tools."

declare -a SERVERS=()
declare -a USERS=()

load_list_file() {
    # $1 = file, $2 = nameref of the array to append to
    local file="$1"
    # shellcheck disable=SC2178
    local -n arr="$2"
    [[ -f "$file" ]] || die "File not found: $file"
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line%%#*}"
        line="$(trim "$line")"
        [[ -n "$line" ]] && arr+=("$line")
    done < "$file" || true
    return 0
}

load_comma_list() {
    # $1 = comma list, $2 = nameref of the array to append to
    local list="$1"
    # shellcheck disable=SC2178
    local -n arr="$2"
    local item
    IFS=',' read -r -a parts <<< "$list"
    for item in "${parts[@]}"; do
        item="$(trim "$item")"
        [[ -n "$item" ]] && arr+=("$item")
    done
}

# Servers: -s wins, then -S, then conf servers_file, then auto servers.txt.
if [[ -n "$SERVERS_ARG" ]]; then
    load_comma_list "$SERVERS_ARG" SERVERS
elif [[ -n "$SERVERS_FILE" ]]; then
    load_list_file "$SERVERS_FILE" SERVERS
elif [[ -n "$SERVERS_FILE_CFG" ]]; then
    load_list_file "$SERVERS_FILE_CFG" SERVERS
else
    auto_servers="$(find_auto_file "servers.txt")"
    [[ -n "$auto_servers" ]] || die "No servers specified and no servers.txt found next to the script or in the current directory. Use -s / -S, or create servers.txt."
    load_list_file "$auto_servers" SERVERS
fi

# Users: CLI wins over the auto-picked users.txt. -u and -U merge.
if [[ -n "$USERS_ARG" || -n "$USERS_FILE" ]]; then
    [[ -n "$USERS_ARG" ]] && load_comma_list "$USERS_ARG" USERS
    [[ -n "$USERS_FILE" ]] && load_list_file "$USERS_FILE" USERS
elif [[ -n "$USERS_FILE_CFG" ]]; then
    load_list_file "$USERS_FILE_CFG" USERS
else
    auto_users="$(find_auto_file "users.txt")"
    [[ -n "$auto_users" ]] || die "No users specified and no users.txt found next to the script or in the current directory. Use -u / -U, or create users.txt."
    load_list_file "$auto_users" USERS
fi

# Deduplicate, preserving order.
dedupe_array() {
    # shellcheck disable=SC2178
    local -n arr="$1"
    local -A seen=()
    local -a out=()
    local elem
    for elem in "${arr[@]}"; do
        if [[ -z "${seen[$elem]+x}" ]]; then
            seen["$elem"]=1
            out+=("$elem")
        fi
    done
    arr=("${out[@]}")
}
dedupe_array SERVERS
dedupe_array USERS

# Exclusions: exact matches, applied after dedupe, before any connection.
filter_excluded() {
    # $1 = nameref of array, $2 = comma list to exclude
    # shellcheck disable=SC2178
    local -n arr="$1"
    local list="$2"
    local -a out=() excl=()
    local elem e
    IFS=',' read -r -a excl <<< "$list"
    for elem in "${arr[@]}"; do
        local skip=false
        for e in "${excl[@]}"; do
            if [[ "$(trim "$e")" == "$elem" ]]; then skip=true; break; fi
        done
        [[ "$skip" == false ]] && out+=("$elem")
    done
    arr=("${out[@]}")
}
if [[ -n "$EXCLUDE_SERVERS_ARG" ]]; then
    filter_excluded SERVERS "$EXCLUDE_SERVERS_ARG"
    log_msg "Excluded servers: $EXCLUDE_SERVERS_ARG"
fi
if [[ -n "$EXCLUDE_USERS_ARG" ]]; then
    filter_excluded USERS "$EXCLUDE_USERS_ARG"
    log_msg "Excluded users: $EXCLUDE_USERS_ARG"
fi

[[ ${#SERVERS[@]} -gt 0 ]] || die "No servers specified. Use -s/--servers or -S/--servers-file."
[[ ${#USERS[@]} -gt 0 ]] || die "No users specified. Use -u/--users or -U/--users-file."

# Validate role names: letters, digits, underscore, dollar; must not start
# with a digit. This also blocks SQL-injection style names before any query.
for user in "${USERS[@]}"; do
    if ! [[ "$user" =~ ^[A-Za-z_][A-Za-z0-9_$]*$ ]]; then
        die "Invalid role name rejected: '$user' (allowed: letters, digits, underscore, dollar; must not start with a digit)"
    fi
done

# ---------------------------------------------------------------------------
# psql helpers and port resolution
# ---------------------------------------------------------------------------
# Ports to try for a server entry with no explicit port, in order.
IFS=',' read -r -a TRY_PORTS <<< "$DEFAULT_PORTS_CFG"
for p in "${TRY_PORTS[@]}"; do
    p="$(trim "$p")"
    [[ "$p" =~ ^[0-9]+$ ]] || die "Invalid port in default_ports / --port / --ports: '$p'"
done

# Split a server entry into host / explicit port / URI.
# Sets: ENTRY_HOST, ENTRY_PORT (empty if none), ENTRY_IS_URI (true/false).
parse_server_entry() {
    local server="$1"
    ENTRY_IS_URI=false
    ENTRY_HOST="$server"
    ENTRY_PORT=""
    if [[ "$server" == postgres://* || "$server" == postgresql://* ]]; then
        ENTRY_IS_URI=true
    elif [[ "$server" == *:* ]]; then
        ENTRY_HOST="${server%%:*}"
        ENTRY_PORT="${server##*:}"
        [[ "$ENTRY_PORT" =~ ^[0-9]+$ ]] || die "Invalid port in server entry: '$server'"
    fi
}

# Run a query against one host:port (or URI) in a given database.
# Prints psql output on stdout. For a URI the database is in the URI,
# so the db argument is ignored there.
run_psql_db() {
    local server="$1" port="$2" db="$3" sql="$4"
    shift 4
    local -a args=(-X -w --no-psqlrc -t -A -F '|')
    if [[ "$server" == postgres://* || "$server" == postgresql://* ]]; then
        args+=("$server")
    else
        args+=(-h "$server" -p "$port" -U "$ADMIN_USER" -d "$db")
    fi
    PGCONNECT_TIMEOUT="$CONNECT_TIMEOUT" PGSSLMODE="$SSLMODE" \
        psql "${args[@]}" "$@" -c "$sql"
}

# Run a query against one host:port (or URI) in the maintenance database.
run_psql() {
    local server="$1" port="$2" sql="$3"
    shift 3
    run_psql_db "$server" "$port" "$DATABASE" "$sql" "$@"
}

# Owned-object count expression for one role in one database:
# tables/views/etc. (pg_class) + schemas + types. It references r
# (pg_roles) and returns a single number; callers wrap it in a SELECT.
owned_objects_sql() {
    printf '%s' "(SELECT count(*) FROM pg_class c WHERE c.relowner = r.oid) + (SELECT count(*) FROM pg_namespace n WHERE n.nspowner = r.oid) + (SELECT count(*) FROM pg_type t WHERE t.typowner = r.oid)"
}

# ---------------------------------------------------------------------------
# Phase 1: scan servers and check role existence
# ---------------------------------------------------------------------------
printf '\n%s=== Phase 1: Scanning Servers & Checking Role Existence ===%s\n' "$BOLD" "$NC"
printf 'Servers to scan : %d\n' "${#SERVERS[@]}"
printf 'Target users    : %s\n\n' "${USERS[*]}"
printf 'Admin user      : %s, database: %s, ports to try: %s\n' "$ADMIN_USER" "$DATABASE" "$DEFAULT_PORTS_CFG"
printf 'All databases   : %s\n\n' "$ALL_DBS"

declare -A SERVER_STATUS=()    # server -> ONLINE | UNREACHABLE
declare -A SERVER_PORT=()      # server -> actual port used (or - for URI)
declare -A USER_EXISTS=()      # "server|user" -> 1 | 0
declare -A USER_IS_SUPER=()    # "server|user" -> t | f
declare -A USER_SESSIONS=()    # "server|user" -> active session count
declare -A USER_OWNED=()       # "server|user" -> owned-object count (all DBs if --all-dbs)
declare -A USER_OWNED_DBS=()   # "server|user" -> "db:count;db:count" (only with --all-dbs)
declare -A SERVER_DBS=()       # server -> space-separated database list (only with --all-dbs)
declare -A USER_BLOCKED=()     # "server|user" -> reason if protected
declare -a DELETION_CANDIDATES=()

is_protected_role() {
    local role="$1"
    local pattern
    IFS=',' read -r -a patterns <<< "$PROTECTED_ROLES"
    for pattern in "${patterns[@]}"; do
        pattern="$(trim "$pattern")"
        # shellcheck disable=SC2053
        if [[ "$role" == $pattern ]]; then
            return 0
        fi
    done
    return 1
}

for server in "${SERVERS[@]}"; do
    parse_server_entry "$server"
    # Candidate ports: explicit port, or the URI (no port to try), or TRY_PORTS.
    declare -a candidate_ports=()
    if [[ "$ENTRY_IS_URI" == true ]]; then
        candidate_ports=("-")
    elif [[ -n "$ENTRY_PORT" ]]; then
        candidate_ports=("$ENTRY_PORT")
    else
        candidate_ports=("${TRY_PORTS[@]}")
    fi

    SERVER_STATUS["$server"]="UNREACHABLE"
    SERVER_PORT["$server"]=""
    version_out=""
    used_port=""
    for try_port in "${candidate_ports[@]}"; do
        printf 'Checking %-40s port %-6s ... ' "$server" "$try_port"
        if [[ "$ENTRY_IS_URI" == true ]]; then
            version_out="$(run_psql "$server" "-" "SELECT split_part(version(), ' ', 1) || ' ' || split_part(version(), ' ', 2);" 2>/dev/null || true)"
        else
            version_out="$(run_psql "$ENTRY_HOST" "$try_port" "SELECT split_part(version(), ' ', 1) || ' ' || split_part(version(), ' ', 2);" 2>/dev/null || true)"
        fi
        if [[ -n "$version_out" ]]; then
            SERVER_STATUS["$server"]="ONLINE"
            SERVER_PORT["$server"]="$try_port"
            used_port="$try_port"
            printf '%sONLINE%s (%s)\n' "$GREEN" "$NC" "$version_out"
            log_msg "SCAN server=$server port=$try_port status=ONLINE version=\"$version_out\""
            break
        else
            printf '%sfailed%s\n' "$YELLOW" "$NC"
            log_msg "SCAN server=$server port=$try_port status=connection failed"
        fi
    done

    if [[ "${SERVER_STATUS[$server]}" != "ONLINE" ]]; then
        printf '%sUNREACHABLE%s (tried port(s): %s)\n' "$RED" "$NC" "${candidate_ports[*]}"
        log_msg "SCAN server=$server status=UNREACHABLE tried_ports=${candidate_ports[*]}"
        continue
    fi

    for user in "${USERS[@]}"; do
        key="${server}|${user}"
        if is_protected_role "$user"; then
            USER_BLOCKED["$key"]="protected system role"
        fi
        # One query: superuser, active sessions, owned objects
        # (pg_class + schemas + types) in the maintenance database.
        # :"target_user" is psql's quoted-identifier substitution.
        if [[ "$ENTRY_IS_URI" == true ]]; then
            role_info="$(run_psql "$server" "-" "SELECT r.rolsuper, (SELECT count(*) FROM pg_stat_activity a WHERE a.usename = r.rolname), ($(owned_objects_sql)) FROM pg_roles r WHERE r.rolname = :'target_user';" -v target_user="$user" 2>/dev/null || true)"
        else
            role_info="$(run_psql "$ENTRY_HOST" "$used_port" "SELECT r.rolsuper, (SELECT count(*) FROM pg_stat_activity a WHERE a.usename = r.rolname), ($(owned_objects_sql)) FROM pg_roles r WHERE r.rolname = :'target_user';" -v target_user="$user" 2>/dev/null || true)"
        fi
        if [[ -n "$role_info" ]]; then
            USER_EXISTS["$key"]="1"
            IFS='|' read -r is_super sess_count owned_count <<< "$role_info"
            USER_IS_SUPER["$key"]="$is_super"
            USER_SESSIONS["$key"]="$sess_count"
            USER_OWNED["$key"]="$owned_count"
            if [[ -z "${USER_BLOCKED[$key]+x}" ]]; then
                DELETION_CANDIDATES+=("$key")
            fi
            # --all-dbs: repeat the owned-object count in every other
            # database on this server. URIs cannot switch database, so
            # they are scanned in the maintenance database only.
            USER_OWNED_DBS["$key"]=""
            if [[ "$ALL_DBS" == true && "$ENTRY_IS_URI" != true ]]; then
                db_list="$(run_psql "$ENTRY_HOST" "$used_port" "SELECT datname FROM pg_database WHERE datallowconn AND datname NOT IN ('template0','template1') ORDER BY 1;" 2>/dev/null || true)"
                if [[ -n "$db_list" ]]; then
                    SERVER_DBS["$server"]="$(printf '%s' "$db_list" | tr '\n' ' ')"
                    owned_detail=""
                    total_owned="$owned_count"
                    while IFS= read -r dbname; do
                        [[ -z "$dbname" ]] && continue
                        [[ "$dbname" == "$DATABASE" ]] && continue
                        db_owned="$(run_psql_db "$ENTRY_HOST" "$used_port" "$dbname" "SELECT ($(owned_objects_sql)) FROM pg_roles r WHERE r.rolname = :'target_user';" -v target_user="$user" 2>/dev/null || echo "0")"
                        db_owned="$(trim "$db_owned")"
                        [[ "$db_owned" =~ ^[0-9]+$ ]] || db_owned="0"
                        total_owned=$((total_owned + db_owned))
                        if [[ "$db_owned" != "0" ]]; then
                            [[ -n "$owned_detail" ]] && owned_detail="$owned_detail;"
                            owned_detail="${owned_detail}${dbname}:${db_owned}"
                        fi
                        log_msg "SCAN server=$server db=$dbname user=$user owned_objects=$db_owned"
                    done <<< "$db_list"
                    USER_OWNED["$key"]="$total_owned"
                    USER_OWNED_DBS["$key"]="$owned_detail"
                    owned_count="$total_owned"
                else
                    log_msg "SCAN server=$server user=$user all-dbs: database list failed; maintenance-DB count only"
                fi
            elif [[ "$ALL_DBS" == true ]]; then
                log_msg "SCAN server=$server user=$user all-dbs: URI entry, maintenance-DB count only"
            fi
            log_msg "SCAN server=$server port=$used_port user=$user exists=true superuser=$is_super active_sessions=$sess_count owned_objects=$owned_count owned_dbs=${USER_OWNED_DBS[$key]:-}"
        else
            USER_EXISTS["$key"]="0"
            USER_IS_SUPER["$key"]="f"
            USER_SESSIONS["$key"]="0"
            USER_OWNED["$key"]="0"
            log_msg "SCAN server=$server port=$used_port user=$user exists=false"
        fi
    done
done

# ---------------------------------------------------------------------------
# Phase 2: pre-deletion report
# ---------------------------------------------------------------------------
printf '\n%s=== Phase 2: Availability & Pre-Deletion Report ===%s\n' "$BOLD" "$NC"
printf '%-34s %-8s %-18s %-12s %-9s %-9s %-9s %s\n' "SERVER" "PORT" "USER" "STATUS" "SUPERUSER" "SESSIONS" "OWNED" "NOTES"
printf '%-34s %-8s %-18s %-12s %-9s %-9s %-9s %s\n' "----------------------------------" "--------" "------------------" "------------" "---------" "---------" "---------" "--------------------"

for server in "${SERVERS[@]}"; do
    if [[ "${SERVER_STATUS[$server]}" != "ONLINE" ]]; then
        printf '%-34s %-8s %-18s %s%-12s%s %-9s %-9s %-9s %s\n' "$server" "-" "(all)" "$RED" "UNREACHABLE" "$NC" "-" "-" "-" "tried all configured ports"
        printf '%s,%s,%s,%s,%s,%s,%s,%s,%s\n' "$server" "-" "(all)" "UNREACHABLE" "-" "-" "-" "tried all configured ports" "" >> "$CSV_FILE"
        continue
    fi
    for user in "${USERS[@]}"; do
        key="${server}|${user}"
        port="${SERVER_PORT[$server]}"
        if [[ "${USER_EXISTS[$key]:-0}" == "1" ]]; then
            if [[ -n "${USER_BLOCKED[$key]+x}" ]]; then
                status="BLOCKED"
                notes="${USER_BLOCKED[$key]} - will NOT be dropped"
            else
                status="EXISTS"
                notes="candidate for deletion"
                if [[ -n "${USER_OWNED_DBS[$key]:-}" ]]; then
                    notes="$notes; owned in ${USER_OWNED_DBS[$key]}"
                fi
            fi
        else
            status="NOT FOUND"
            notes="nothing to drop"
        fi
        printf '%-34s %-8s %-18s %-12s %-9s %-9s %-9s %s\n' "$server" "$port" "$user" "$status" "${USER_IS_SUPER[$key]:-f}" "${USER_SESSIONS[$key]:-0}" "${USER_OWNED[$key]:-0}" "$notes"
        printf '%s,%s,%s,%s,%s,%s,%s,%s,%s\n' "$server" "$port" "$user" "$status" "${USER_IS_SUPER[$key]:-f}" "${USER_SESSIONS[$key]:-0}" "${USER_OWNED[$key]:-0}" "$notes" "${USER_OWNED_DBS[$key]:-}" >> "$CSV_FILE"
    done
done

printf '\nServers online: %d of %d. Deletion candidates: %d.\n' \
    "$(printf '%s\n' "${SERVER_STATUS[@]}" | grep -c ONLINE || true)" "${#SERVERS[@]}" "${#DELETION_CANDIDATES[@]}"

if [[ "$DRY_RUN" == true ]]; then
    printf '\n%s--dry-run: stopping after the report. No roles were dropped, no email sent.%s\n' "$YELLOW" "$NC"
    log_msg "DRY-RUN complete: candidates=${#DELETION_CANDIDATES[@]}"
    printf 'Log: %s\nCSV: %s\n' "$LOG_FILE" "$CSV_FILE"
    exit 0
fi

if [[ ${#DELETION_CANDIDATES[@]} -eq 0 ]]; then
    printf '\nNo roles to drop. Nothing was changed.\n'
    log_msg "No deletion candidates; exiting without changes"
    printf 'Log: %s\nCSV: %s\n' "$LOG_FILE" "$CSV_FILE"
    exit 0
fi

# ---------------------------------------------------------------------------
# Approval gate - per item by default
# ---------------------------------------------------------------------------
# Each candidate is approved (or skipped) on its own, so one bad row
# cannot take the rest with it. --approve-all restores the old gate:
# type DROP once to approve every candidate. --yes approves them all
# without prompting. Typing q at a prompt aborts the whole run.
declare -a APPROVED_CANDIDATES=()
if [[ "$AUTO_YES" == true ]]; then
    APPROVED_CANDIDATES=("${DELETION_CANDIDATES[@]}")
    log_msg "Approval skipped with --yes (${#APPROVED_CANDIDATES[@]} approved)"
elif [[ "$APPROVE_ALL" == true ]]; then
    printf '\n%sWARNING: this will DROP %d role(s) on the servers above.%s\n' "$RED" "${#DELETION_CANDIDATES[@]}" "$NC"
    printf 'Type DROP (exactly, in capitals) to approve them all, or anything else to abort: '
    IFS= read -r approval || approval=""
    if [[ "$approval" != "DROP" ]]; then
        printf 'Aborted by operator. No roles were dropped.\n'
        log_msg "Aborted at approval gate (answer was not DROP)"
        exit 1
    fi
    APPROVED_CANDIDATES=("${DELETION_CANDIDATES[@]}")
    log_msg "Approval given at gate (typed DROP, all ${#APPROVED_CANDIDATES[@]} approved)"
else
    printf '\n%sApproval, one candidate at a time.%s\n' "$BOLD" "$NC"
    printf 'Answer y to drop it, anything else to skip it, a to approve the rest, q to abort the run.\n'
    approve_rest=false
    for key in "${DELETION_CANDIDATES[@]}"; do
        server="${key%%|*}"
        user="${key#*|}"
        if [[ "$approve_rest" == true ]]; then
            APPROVED_CANDIDATES+=("$key")
            log_msg "APPROVED server=$server user=$user (approve-rest)"
            continue
        fi
        printf 'Drop %-18s on %-34s (port %s, superuser %s, sessions %s, owned %s)? [y/N/a/q] ' \
            "$user" "$server" "${SERVER_PORT[$server]:--}" "${USER_IS_SUPER[$key]:-f}" "${USER_SESSIONS[$key]:-0}" "${USER_OWNED[$key]:-0}"
        IFS= read -r answer || answer=""
        case "$answer" in
            y|Y|yes|YES)
                APPROVED_CANDIDATES+=("$key")
                log_msg "APPROVED server=$server user=$user" ;;
            a|A|all|ALL)
                approve_rest=true
                APPROVED_CANDIDATES+=("$key")
                log_msg "APPROVED server=$server user=$user (approve-rest started)" ;;
            q|Q|quit|QUIT)
                printf 'Aborted by operator. No roles were dropped.\n'
                log_msg "Aborted at approval gate (q on server=$server user=$user)"
                exit 1 ;;
            *)
                printf 'Skipped.\n'
                log_msg "SKIPPED server=$server user=$user (not approved)" ;;
        esac
    done
    printf 'Approved %d of %d candidate(s).\n' "${#APPROVED_CANDIDATES[@]}" "${#DELETION_CANDIDATES[@]}"
fi

if [[ ${#APPROVED_CANDIDATES[@]} -eq 0 ]]; then
    printf '\nNo roles were approved. Nothing was changed.\n'
    log_msg "No roles approved; exiting without changes"
    printf 'Log: %s\nCSV: %s\n' "$LOG_FILE" "$CSV_FILE"
    exit 0
fi

# ---------------------------------------------------------------------------
# Phase 3: drop the approved roles
# ---------------------------------------------------------------------------
printf '\n%s=== Phase 3: Dropping Roles ===%s\n' "$BOLD" "$NC"

declare -A DROP_RESULT=()   # "server|user" -> DROPPED | FAILED
dropped_count=0
failed_count=0

drop_one() {
    # $1 = server entry, $2 = port, $3 = role, $4 = is_uri (true/false)
    local server="$1" port="$2" role="$3" is_uri="$4"
    local host="$server"
    if [[ "$is_uri" != true ]]; then
        parse_server_entry "$server"
        host="$ENTRY_HOST"
    fi
    # Terminate sessions first, if requested.
    if [[ "$TERMINATE_SESSIONS" == true ]]; then
        run_psql "$host" "$port" "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE usename = :'target_user' AND pid <> pg_backend_pid();" -v target_user="$role" >/dev/null 2>&1 || true
        log_msg "DROP server=$server user=$role terminated sessions (if any)"
    fi
    # Reassign / drop owned objects first, if requested. With --all-dbs
    # this runs in every database found on the server, not just the
    # maintenance database; otherwise it runs there only.
    if [[ -n "$REASSIGN_TO" ]]; then
        local -a reassign_dbs=("$DATABASE")
        if [[ "$ALL_DBS" == true && -n "${SERVER_DBS[$server]:-}" ]]; then
            # shellcheck disable=SC2206
            reassign_dbs=(${SERVER_DBS[$server]})
        fi
        local rdb
        for rdb in "${reassign_dbs[@]}"; do
            run_psql_db "$host" "$port" "$rdb" "REASSIGN OWNED BY :'target_user' TO :'reassign_to';" -v target_user="$role" -v reassign_to="$REASSIGN_TO" >/dev/null 2>&1 || true
            run_psql_db "$host" "$port" "$rdb" "DROP OWNED BY :'target_user';" -v target_user="$role" >/dev/null 2>&1 || true
        done
        log_msg "DROP server=$server user=$role reassigned owned objects to $REASSIGN_TO in db(s): ${reassign_dbs[*]}"
    fi
    # DROP ROLE with psql's quoted-identifier substitution - never raw text.
    run_psql "$host" "$port" "DROP ROLE :'target_user';" -v target_user="$role"
}

for key in "${APPROVED_CANDIDATES[@]}"; do
    server="${key%%|*}"
    user="${key#*|}"
    port="${SERVER_PORT[$server]}"
    parse_server_entry "$server"
    is_uri="$ENTRY_IS_URI"
    printf 'Dropping %-18s on %-34s (port %s) ... ' "$user" "$server" "$port"
    if drop_one "$server" "$port" "$user" "$is_uri" >/dev/null 2>&1; then
        DROP_RESULT["$key"]="DROPPED"
        dropped_count=$((dropped_count + 1))
        printf '%sDROPPED%s\n' "$GREEN" "$NC"
        log_msg "DROP server=$server port=$port user=$user result=DROPPED"
    else
        DROP_RESULT["$key"]="FAILED"
        failed_count=$((failed_count + 1))
        printf '%sFAILED%s (see log)\n' "$RED" "$NC"
        log_msg "DROP server=$server port=$port user=$user result=FAILED"
    fi
done

# ---------------------------------------------------------------------------
# Phase 4: verify each drop
# ---------------------------------------------------------------------------
printf '\n%s=== Phase 4: Verification ===%s\n' "$BOLD" "$NC"
verified_count=0
still_exists_count=0

declare -A VERIFY_RESULT=()   # "server|user" -> verified gone | STILL EXISTS | skipped
for key in "${APPROVED_CANDIDATES[@]}"; do
    server="${key%%|*}"
    user="${key#*|}"
    if [[ "${DROP_RESULT[$key]:-}" != "DROPPED" ]]; then
        still_exists_count=$((still_exists_count + 1))
        VERIFY_RESULT["$key"]="skipped"
        printf '%-18s on %-34s : %snot dropped, skipping verification%s\n' "$user" "$server" "$YELLOW" "$NC"
        log_msg "VERIFY server=$server user=$user result=skipped (drop ${DROP_RESULT[$key]:-unknown})"
        continue
    fi
    port="${SERVER_PORT[$server]}"
    parse_server_entry "$server"
    host="$server"
    [[ "$ENTRY_IS_URI" != true ]] && host="$ENTRY_HOST"
    still="$(run_psql "$host" "$port" "SELECT count(*) FROM pg_roles WHERE rolname = :'target_user';" -v target_user="$user" 2>/dev/null || echo "?" )"
    still="$(trim "$still")"
    if [[ "$still" == "0" ]]; then
        verified_count=$((verified_count + 1))
        VERIFY_RESULT["$key"]="verified gone"
        printf '%-18s on %-34s : %sverified gone%s\n' "$user" "$server" "$GREEN" "$NC"
        log_msg "VERIFY server=$server user=$user result=verified gone"
    else
        still_exists_count=$((still_exists_count + 1))
        VERIFY_RESULT["$key"]="STILL EXISTS"
        printf '%-18s on %-34s : %sSTILL EXISTS / could not verify (count=%s)%s\n' "$user" "$server" "$RED" "$still" "$NC"
        log_msg "VERIFY server=$server user=$user result=STILL EXISTS or unverified count=$still"
    fi
done

# ---------------------------------------------------------------------------
# Summary and email
# ---------------------------------------------------------------------------
if [[ $failed_count -eq 0 && $still_exists_count -eq 0 ]]; then
    RUN_STATUS="SUCCESS"
elif [[ $dropped_count -gt 0 ]]; then
    RUN_STATUS="PARTIAL"
else
    RUN_STATUS="FAILED"
fi

printf '\n%s=== Summary ===%s\n' "$BOLD" "$NC"
printf 'Status          : %s\n' "$RUN_STATUS"
printf 'Dropped         : %d\n' "$dropped_count"
printf 'Failed to drop  : %d\n' "$failed_count"
printf 'Verified gone   : %d\n' "$verified_count"
printf 'Still present   : %d\n' "$still_exists_count"
printf 'Log             : %s\n' "$LOG_FILE"
printf 'CSV             : %s\n' "$CSV_FILE"
log_msg "SUMMARY status=$RUN_STATUS dropped=$dropped_count failed=$failed_count verified=$verified_count still_exists=$still_exists_count"

# Email the summary, even on partial failure. A missing mail command is
# warned about, but must not hide a failed drop.
#
# Transports (mail_cmd in the conf, or --mail-cmd):
#   mailx    - the mailx binary, with the CSV and log attached
#              (GNU mailx uses -A, heirloom mailx uses -a)
#   sendmail - /usr/sbin/sendmail (or sendmail_path), with a MIME
#              multipart message carrying the CSV and log as attachments
#   auto     - mailx if present, else sendmail, else no email
# The body is a short summary with a per-server / per-user table.
# The full detail is in the attached log and CSV, not inlined.
if [[ "$NO_EMAIL" == true ]]; then
    printf 'Email skipped with --no-email.\n'
    log_msg "EMAIL skipped: --no-email"
elif [[ -z "$EMAIL_TO" ]]; then
    printf '%sWarning:%s email_to is empty in the conf file; no email sent.\n' "$YELLOW" "$NC"
    log_msg "EMAIL skipped: email_to empty"
else
    subject="pg_drop_users $RUN_STATUS: dropped $dropped_count, failed $failed_count (run $RUN_ID)"
    body_file="${LOG_FILE}.email_body.txt"
    {
        printf 'pg_drop_users run %s\n\n' "$RUN_ID"
        printf 'Status: %s\nDropped: %d\nFailed: %d\nVerified gone: %d\nStill present: %d\nApproved: %d of %d candidate(s)\n\n' \
            "$RUN_STATUS" "$dropped_count" "$failed_count" "$verified_count" "$still_exists_count" "${#APPROVED_CANDIDATES[@]}" "${#DELETION_CANDIDATES[@]}"
        printf 'Per-server results:\n'
        for server in "${SERVERS[@]}"; do
            printf '  %s (port %s): %s\n' "$server" "${SERVER_PORT[$server]:--}" "${SERVER_STATUS[$server]:-unknown}"
            for user in "${USERS[@]}"; do
                key="${server}|${user}"
                if [[ -n "${USER_BLOCKED[$key]+x}" ]]; then
                    printf '    %-18s BLOCKED (%s)\n' "$user" "${USER_BLOCKED[$key]}"
                elif [[ "${USER_EXISTS[$key]:-0}" != "1" ]]; then
                    printf '    %-18s NOT FOUND\n' "$user"
                elif [[ -n "${DROP_RESULT[$key]+x}" ]]; then
                    printf '    %-18s %s / %s\n' "$user" "${DROP_RESULT[$key]}" "${VERIFY_RESULT[$key]:-}"
                else
                    printf '    %-18s not approved / not dropped\n' "$user"
                fi
            done
        done
        printf '\nLog: %s\nCSV: %s\n' "$LOG_FILE" "$CSV_FILE"
        printf 'The audit log and CSV summary are attached to this email.\n'
    } > "$body_file"

    # Resolve the transport.
    transport=""
    sendmail_bin=""
    if [[ "$MAIL_CMD" == "mailx" || "$MAIL_CMD" == "auto" ]]; then
        if command -v mailx >/dev/null 2>&1; then
            transport="mailx"
        elif [[ "$MAIL_CMD" == "mailx" ]]; then
            transport=""
        fi
    fi
    if [[ -z "$transport" && ( "$MAIL_CMD" == "sendmail" || "$MAIL_CMD" == "auto" ) ]]; then
        if [[ -x "$SENDMAIL_PATH" ]]; then
            sendmail_bin="$SENDMAIL_PATH"
            transport="sendmail"
        elif command -v sendmail >/dev/null 2>&1; then
            sendmail_bin="$(command -v sendmail)"
            transport="sendmail"
        fi
    fi

    if [[ -z "$transport" ]]; then
        printf '%sWarning:%s mail command %s not found; no email sent. See the log: %s\n' "$YELLOW" "$NC" "$MAIL_CMD" "$LOG_FILE"
        log_msg "EMAIL skipped: mail transport $MAIL_CMD not found"
    elif [[ "$transport" == "mailx" ]]; then
        # GNU mailx attaches with -A, heirloom mailx with -a.
        attach_flag="-a"
        if mailx -V 2>&1 | grep -qi gnu; then attach_flag="-A"; fi
        if [[ -n "$EMAIL_FROM" ]]; then
            mailx -s "$subject" -r "$EMAIL_FROM" "$attach_flag" "$CSV_FILE" "$attach_flag" "$LOG_FILE" "$EMAIL_TO" < "$body_file" \
                && log_msg "EMAIL sent to $EMAIL_TO via mailx status=$RUN_STATUS (CSV and log attached)" \
                || log_msg "EMAIL failed to send to $EMAIL_TO via mailx (mailx exited non-zero)"
        else
            mailx -s "$subject" "$attach_flag" "$CSV_FILE" "$attach_flag" "$LOG_FILE" "$EMAIL_TO" < "$body_file" \
                && log_msg "EMAIL sent to $EMAIL_TO via mailx status=$RUN_STATUS (CSV and log attached)" \
                || log_msg "EMAIL failed to send to $EMAIL_TO via mailx (mailx exited non-zero)"
        fi
    else
        # sendmail: build a MIME multipart message ourselves, so the
        # CSV and log travel as real attachments, not inlined text.
        mime_file="${LOG_FILE}.email_mime.txt"
        boundary="pgdropusers-${RUN_ID}-$$"
        {
            printf 'To: %s\n' "$EMAIL_TO"
            [[ -n "$EMAIL_FROM" ]] && printf 'From: %s\n' "$EMAIL_FROM"
            printf 'Subject: %s\n' "$subject"
            printf 'MIME-Version: 1.0\n'
            printf 'Content-Type: multipart/mixed; boundary="%s"\n' "$boundary"
            printf '\n--%s\nContent-Type: text/plain; charset="utf-8"\n\n' "$boundary"
            cat "$body_file"
            for attach in "$CSV_FILE" "$LOG_FILE"; do
                printf '\n--%s\n' "$boundary"
                printf 'Content-Type: text/plain; name="%s"\n' "$(basename "$attach")"
                if command -v base64 >/dev/null 2>&1; then
                    printf 'Content-Transfer-Encoding: base64\n'
                    printf 'Content-Disposition: attachment; filename="%s"\n\n' "$(basename "$attach")"
                    base64 "$attach"
                else
                    printf 'Content-Disposition: attachment; filename="%s"\n\n' "$(basename "$attach")"
                    cat "$attach"
                fi
            done
            printf '\n--%s--\n' "$boundary"
        } > "$mime_file"
        if [[ -n "$EMAIL_FROM" ]]; then
            "$sendmail_bin" -t -i -f "$EMAIL_FROM" < "$mime_file" \
                && log_msg "EMAIL sent to $EMAIL_TO via sendmail status=$RUN_STATUS (CSV and log attached)" \
                || log_msg "EMAIL failed to send to $EMAIL_TO via sendmail (sendmail exited non-zero)"
        else
            "$sendmail_bin" -t -i < "$mime_file" \
                && log_msg "EMAIL sent to $EMAIL_TO via sendmail status=$RUN_STATUS (CSV and log attached)" \
                || log_msg "EMAIL failed to send to $EMAIL_TO via sendmail (sendmail exited non-zero)"
        fi
        rm -f "$mime_file"
    fi
    rm -f "$body_file"
fi

if [[ "$RUN_STATUS" == "SUCCESS" ]]; then
    exit 0
else
    exit 1
fi
