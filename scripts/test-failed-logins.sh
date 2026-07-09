#!/usr/bin/env bash
#
# test-failed-logins.sh
#
# Generates repeated failed authentication attempts against the pg12
# and/or pg18 containers, to exercise the "Repeated failed login
# attempts" Grafana alert (fires at >5 failures/5min per source IP)
# and to confirm the auth_failure pipeline in Promtail/Loki is working.
#
# Usage:
#   ./test-failed-logins.sh [target] [attempts] [user]
#
#   target    pg12 | pg18 | both   (default: both)
#   attempts  number of failed attempts to send per target (default: 8)
#   user      username to attempt login as (default: postgres)
#
# Examples:
#   ./test-failed-logins.sh
#   ./test-failed-logins.sh pg18 15
#   ./test-failed-logins.sh pg12 6 app_user
#
set -euo pipefail

TARGET="${1:-both}"
ATTEMPTS="${2:-8}"
DBUSER="${3:-postgres}"
HOST="${PGHOST:-localhost}"
DB="testdb"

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

attempt_logins() {
  local name="$1" port="$2"
  echo "=================================================="
  echo ">> $name (port $port): sending $ATTEMPTS failed login attempts as user '$DBUSER' ..."

  # sanity check the port is reachable at all
  if ! PGCONNECT_TIMEOUT=3 PGPASSWORD="wrong-password" psql -h "$HOST" -p "$port" -U "$DBUSER" -d "$DB" -c '\q' 2>/dev/null; then
    : # expected to fail (that's the point) -- just probing connectivity below
  fi

  local ok=0 fail=0
  for i in $(seq 1 "$ATTEMPTS"); do
    if PGCONNECT_TIMEOUT=3 PGPASSWORD="definitely-wrong-$RANDOM" \
        psql -h "$HOST" -p "$port" -U "$DBUSER" -d "$DB" -c '\q' >/dev/null 2>&1; then
      ok=$((ok+1))
      echo "   [$i/$ATTEMPTS] unexpectedly succeeded (check credentials/hba config)"
    else
      fail=$((fail+1))
      echo "   [$i/$ATTEMPTS] failed as expected"
    fi
    sleep 0.3
  done

  echo "   -> $fail/$ATTEMPTS failed logins generated against $name"
  echo
}

case "$TARGET" in
  pg12) attempt_logins "pg12" "$(port_for pg12)" ;;
  pg18) attempt_logins "pg18" "$(port_for pg18)" ;;
  both)
    attempt_logins "pg12" "$(port_for pg12)"
    attempt_logins "pg18" "$(port_for pg18)"
    ;;
  *)
    echo "Unknown target '$TARGET'. Use pg12, pg18, or both." >&2
    exit 1
    ;;
esac

cat <<EOF
Done.

Check results:
  - Grafana dashboard -> "PostgreSQL Audit Overview" -> "Recent Failed Logins" panel
  - Grafana -> Alerting -> Alert rules -> "Repeated failed login attempts"
    (should move to Pending/Firing within ~1-2 minutes if attempts > 5 in 5m)
  - Or query Loki directly:
      logcli query '{job="postgres_audit", event_type="auth_failure"}' --since=10m
EOF