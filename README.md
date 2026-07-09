# PostgreSQL pgAudit Observability Stack

Adds Loki + Promtail + Grafana on top of the existing pg12/pg18 pgAudit
benchmark setup, so audit logs are collected, parsed into structured
fields, visualized, and alerted on.

## What changed / was added

| File | Purpose |
|---|---|
| `postgresql.conf` | Enables `logging_collector`, writes logs to `/var/log/postgresql`, sets a fixed `log_line_prefix`, and tunes `pgaudit.log = 'ddl, role, write'` so DDL, privilege (ROLE), and DML (WRITE) events are all captured. |
| `docker-compose.yml` | Adds `pg12_logs`/`pg18_logs` volumes, and `loki`, `promtail`, `grafana` services. |
| `loki/loki-config.yaml` | Single-node Loki, filesystem storage, 30-day retention. |
| `promtail/promtail-config.yaml` | Tails each instance's log file, splits the prefix into fields (timestamp, pid, db_user, db_name, client_addr, level), then parses `AUDIT:` lines into `audit_class`/`audit_command`/`object_type`, and flags failed-login/connection lines. |
| `grafana/provisioning/datasources/datasource.yml` | Auto-provisions the Loki datasource (`uid: loki_ds`). |
| `grafana/provisioning/dashboards/dashboard.yml` + `grafana/dashboards/pgaudit-overview.json` | Auto-provisions the "PostgreSQL Audit (pgAudit) Overview" dashboard. |
| `grafana/provisioning/alerting/*.yaml` | Auto-provisions 4 alert rules, a placeholder webhook contact point, and a notification policy. |

## Log parsing design

Postgres is configured with:

```
log_line_prefix = '%m [%p]: user=%u,db=%d,app=%a,client=%h '
```

producing lines like:

```
2026-07-09 10:15:23.456 UTC [4321]: user=app_user,db=testdb,app=psql,client=172.18.0.4 LOG:  AUDIT: SESSION,3,1,WRITE,DELETE,TABLE,public.orders,"DELETE FROM orders WHERE id = 5",<none>
```

Promtail's pipeline:
1. A regex stage splits timestamp/pid/user/db/app/client/level/message.
2. Postgres' own timestamp is used as the Loki entry timestamp.
3. If `message` contains `AUDIT:`, a second regex extracts `audit_class`
   (READ/WRITE/DDL/ROLE/MISC), `audit_command` (SELECT/DELETE/CREATE
   TABLE/GRANT/...), and `object_type`, and labels the entry
   `event_type="audit"`.
4. Lines containing `password authentication failed` / `no pg_hba.conf
   entry` are labeled `event_type="auth_failure"` (Postgres always logs
   these as FATAL regardless of `log_connections`).
5. `connection authorized` / `disconnection:` lines are labeled
   `event_type="connection"`.

Only low-cardinality fields are promoted to **labels**
(`instance`, `level`, `event_type`, `audit_class`, `audit_command`,
`db_user`, `db_name`, and `client_addr` for the auth-failure stream
only) to keep Loki's index small; everything else (pid, statement id,
full statement text) stays in the log line body, searchable but
unindexed.

## Running it

```bash
docker compose up -d --build
```

- Postgres 12 → `localhost:5432`, Postgres 18 → `localhost:5433` (user `postgres` / password `test`)
- Grafana → http://localhost:3000 (`admin` / `admin`)
- Loki API → http://localhost:3100
- Dashboard: Dashboards → **PostgreSQL Audit** folder → **PostgreSQL Audit (pgAudit) Overview**
- Alert rules: Alerting → Alert rules → **PostgreSQL Audit** folder

## Dashboard panels

- Stat row: audit events, DELETE count, DDL count, failed logins (over the selected time range)
- Time series: audit events by class, DML commands by type, failed logins by source IP
- Table: top DB users by DELETE count
- Log panels: recent DDL changes, recent privilege modifications, recent failed logins, recent DELETEs
- `instance` template variable to filter by pg12 / pg18 / both

## Alert rules provisioned

All four evaluate every 1 minute over a trailing 5-minute window (LogQL `count_over_time`):

1. **Excessive DELETEs** — `audit_command="DELETE"` count > 20 per user, 5m
2. **DDL changes** — `audit_class="DDL"` count > 5, 5m
3. **Repeated failed logins** — `event_type="auth_failure"` count > 5 per source IP, 5m (brute-force detection)
4. **Privilege / role modification** — any `audit_class="ROLE"` event (GRANT/REVOKE/CREATE ROLE/ALTER ROLE/DROP ROLE) fires immediately

Thresholds live in `grafana/provisioning/alerting/rules.yaml` — adjust
the `evaluator.params` values to fit your environment.

**Before relying on these in production:** edit
`grafana/provisioning/alerting/contactpoints.yaml` and replace the
placeholder webhook URL with a real Slack/PagerDuty/Teams endpoint, or
swap it for an `email` receiver and set `GF_SMTP_*` env vars on the
`grafana` service.

## Testing / triggering each alert manually

```bash
export PGPASSWORD=test

# 1. Excessive DELETEs
psql -h localhost -p 5432 -U postgres -d testdb -c "
  CREATE TABLE IF NOT EXISTS scratch (id serial, v int);
  INSERT INTO scratch (v) SELECT generate_series(1,30);
"
for i in $(seq 1 25); do
  psql -h localhost -p 5432 -U postgres -d testdb -c "DELETE FROM scratch WHERE id = $i;"
done

# 2. DDL changes
for i in $(seq 1 6); do
  psql -h localhost -p 5432 -U postgres -d testdb -c "CREATE TABLE tmp_$i (id int); DROP TABLE tmp_$i;"
done

# 3. Failed logins (wrong password, 6+ attempts)
for i in $(seq 1 6); do
  PGPASSWORD=wrong psql -h localhost -p 5432 -U postgres -d testdb -c '\q' 2>/dev/null
done

# 4. Privilege modification
psql -h localhost -p 5432 -U postgres -d testdb -c "
  CREATE ROLE demo_role LOGIN PASSWORD 'demo';
  GRANT SELECT ON scratch TO demo_role;
"
```

Each should show up in the dashboard's log panels within ~30s (Promtail
scrape) and fire its alert within ~1-2 minutes (1m evaluation interval
+ `for` duration).

## Notes / tuning

- `pgaudit.log = 'ddl, role, write'` intentionally excludes `read`
  (SELECT auditing) to control log volume; add `read` if you need full
  SELECT auditing, but expect much higher log volume and adjust
  `ingestion_rate_mb` in `loki-config.yaml` accordingly.
- `log_statement = 'none'` avoids double-logging DDL/writes that
  pgaudit already records in more detail.
- Loki retention is set to 30 days (`table_manager.retention_period:
  720h`) — change to match your compliance requirements.
- The pg12 and pg18 containers share `postgresql.conf`; only their
  `pg_hba*.conf` differ (md5 vs scram-sha-256), matching the original
  setup.
