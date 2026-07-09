#!/usr/bin/env bash
#
# test-excessive-deletes.sh
#
# Seeds a scratch table then fires repeated DELETE statements against
# pg12 and/or pg18, to exercise the "Excessive DELETE statements"
# Grafana alert (fires at >20 DELETEs/5min per user) and to confirm
# the audit_command="DELETE" pipeline in Promtail/Loki is working.
#
# Usage:
#   ./test-excessive-deletes.sh [target] [count] [user]
#
#   target    pg12 | pg18 | both   (default: both)
#   count     number of DELETE statements to run per target (default: 25)
#   user      db user to connect / run DELETEs as (default: postgres)
#
# Examples:
#   ./test-excessive-deletes.sh
#   ./test-excessive-deletes.sh pg18 30
#   ./test-excessive-deletes.sh pg12 25 app_user
#
# Requires PGPASSWORD to be set if the user is not "postgres" with the
# default "test" password from docker-compose.yml.
#
set -euo pipefail

TARGET="${1:-both}"
COUNT="${2:-25}"
DBUSER="${3:-postgres}"
HOST="${PGHOST:-localhost}"
DB="testdb"
export PGPASSWORD="${PGPASSWORD:-test}"

# Avoid associative arrays (`declare -A`) -- not supported by the
# ancient bash 3.2 that ships as /bin/bash on macOS.
port_for() {
  case "$1" in
    pg12) echo 5432 ;;
    pg18) echo 5433 ;;
    *) echo "Unknown target '$1'. Use pg12, pg18, or both." >&2; exit 1 ;;
  esac
}

if ! command -v psql >/dev/null 2>&1; then
  echo "psql not found. Install the postgresql-client package first." >&2
  exit 1
fi

run_deletes() {
  local name="$1" port="$2"
  echo "=================================================="
  echo ">> $name (port $port): seeding scratch table and running $COUNT DELETEs as '$DBUSER' ..."

  if ! psql -h "$HOST" -p "$port" -U "$DBUSER" -d "$DB" -v ON_ERROR_STOP=1 -q -c "
    CREATE TABLE IF NOT EXISTS scratch (id serial PRIMARY KEY, v int);
    TRUNCATE scratch;
    INSERT INTO scratch (v) SELECT generate_series(1, $COUNT);
  " ; then
    echo "   FAILED to seed $name -- check connection/credentials, skipping." >&2
    echo
    return
  fi

  local ok=0 fail=0
  for i in $(seq 1 "$COUNT"); do
    if psql -h "$HOST" -p "$port" -U "$DBUSER" -d "$DB" -q -c "DELETE FROM scratch WHERE id = $i;" >/dev/null 2>&1; then
      ok=$((ok+1))
    else
      fail=$((fail+1))
      echo "   [$i/$COUNT] DELETE failed"
    fi
  done

  echo "   -> $ok/$COUNT DELETE statements executed against $name"
  echo
}

case "$TARGET" in
  pg12) run_deletes "pg12" "$(port_for pg12)" ;;
  pg18) run_deletes "pg18" "$(port_for pg18)" ;;
  both)
    run_deletes "pg12" "$(port_for pg12)"
    run_deletes "pg18" "$(port_for pg18)"
    ;;
  *)
    echo "Unknown target '$TARGET'. Use pg12, pg18, or both." >&2
    exit 1
    ;;
esac

cat <<EOF
Done.

Check results:
  - Grafana dashboard -> "PostgreSQL Audit Overview" -> "Recent DELETE Statements" panel
  - Grafana -> Alerting -> Alert rules -> "Excessive DELETE statements"
    (should move to Pending/Firing within ~1-2 minutes if count > 20 in 5m)
  - Or query Loki directly:
      logcli query '{job="postgres_audit", event_type="audit", audit_command="DELETE"}' --since=10m
EOF