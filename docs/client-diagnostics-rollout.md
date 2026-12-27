# Client diagnostics: rollout, monitoring and rollback

Nothing here has been run against production. No deploy, push, package publish or production migration was performed.

## 0. What ships

* Three new tables (`ClientDiagnosticReports`, `ClientConnectionAttempts`, `ClientDiagnosticServerAvailabilitySnapshots`), migration `20261227142410_AddClientDiagnostics` (create-only, includes a partial unique index on `AttemptId`).
* Three anonymous endpoints, eleven admin read endpoints, two background services (cleanup, availability snapshots; both start only when `ClientDiagnostics` is enabled / their switch is on).
* Everything is **inert by default**: `ClientDiagnostics:Enabled=false`, failover flags `false`.
* The migration and the code touch no existing table, column, endpoint, enum or option.

## 1. Configuration (environment variables, `__` = section separator)

| Variable | Default | Meaning |
|---|---|---|
| `ClientDiagnostics__Enabled` | `false` | master switch for POST ingest/batch (off → `Disabled` answer, nothing stored) |
| `ClientDiagnostics__ConnectionReportsEnabled` | `true` | accept success events |
| `ClientDiagnostics__FailureReportsEnabled` | `true` | accept failure events |
| `ClientDiagnostics__RequireHttps` | `true` | set `false` only behind a proxy that does not forward `X-Forwarded-Proto` |
| `ClientDiagnostics__AnonymousRateLimitRequests` / `__AuthenticatedRateLimitRequests` / `__RateLimitWindowSeconds` | 300 / 120 / 60 | per IP (anonymous; high on purpose, many clients share one NAT/proxy address) or per user |
| `ClientDiagnostics__MaxBatchReports` / `__MaxReportBytes` / `__MaxRequestBytes` / `__MaxTimelineEntries` | 50 / 32768 / 524288 / 50 | can only be lowered |
| `ClientDiagnostics__MaxReportAgeDays` | `30` | older reports are rejected `TooOld` |
| `ClientDiagnostics__Policy__AutomaticFailoverEnabled` | `false` | hint for clients; backend never fails over |
| `ClientDiagnostics__Policy__ManualSelectionFailoverEnabled` | `false` | same, for user-chosen servers |
| `ClientDiagnostics__Policy__SuccessfulSessionSampleRate` | `1.0` | 0..1 |
| `ClientDiagnostics__Policy__*` | see API doc | `SameServerRetryCount`, `TransportTimeoutMs`, `VpnHandshakeTimeoutMs`, `MaxAlternativeServers`, `ServerCooldownSeconds`, `MaxRecoveryDurationSeconds`, `InitialRecoveryDelaySeconds`, `MaxRecoveryDelaySeconds`, `RetryJitterPercent`, `PolicyCacheSeconds`, `PolicyVersion` |
| `ClientDiagnostics__Platforms__Android__Enabled` / `__AutomaticFailoverEnabled` / `__ManualSelectionFailoverEnabled` / `__MinClientVersion` | unset | per-platform rollout (`Android`, `Windows`, `macOS`, `iOS`, `Linux`) |
| `ClientDiagnostics__Retention__CleanupEnabled` | `true` | independent cleanup switch |
| `ClientDiagnostics__Retention__ReportRetentionDays` / `__AttemptRetentionDays` | 30 / 30 | |
| `ClientDiagnostics__Retention__BatchSize` / `__MaxBatchesPerRun` / `__RunIntervalMinutes` / `__PauseBetweenBatchesMs` | 1000 / 50 / 60 / 200 | |
| `ClientDiagnostics__Availability__MinAttempts` / `__MinInstallations` / `__DegradedFailureRate` / `__UnavailableFailureRate` / `__ConcentrationShare` / `__MinContrastingInstallations` | 20 / 5 / 0.25 / 0.80 / 0.80 / 3 | availability classification thresholds |
| `ClientDiagnostics__Availability__ProviderRestrictionEnabled` | `false` | enables "possible provider/ASN restriction" classification (off: never claimed) |
| `ClientDiagnostics__Availability__SnapshotEnabled` / `__SnapshotIntervalMinutes` / `__SnapshotHeartbeatHours` | `true` / 5 / 6 | availability history recorder |
| `ClientDiagnostics__Availability__ProbeStaleAfterMinutes` / `__HistoricalUnavailableShare` / `__MinHistoryCoverage` / `__CurrentFallbackWindowMinutes` | 60 / 0.5 / 0.5 / 15 | history evaluation |
| `ClientDiagnostics__Network__AsnDatabasePath` | empty | path to a MaxMind GeoLite2/GeoIP2 **ASN** `.mmdb` you supply (never downloaded; empty or missing means ASN stays null; re-checked every 10 min) |
| `ClientDiagnostics__Network__MaxAttributionDelayMinutes` | 5 | reports uploaded later than this after occurrence get no country/ASN |
| `ClientDiagnostics__AdminMaxRangeDays` / `__AdminMaxPageSize` | 31 / 200 | analytics bounds |

Invalid values never stop the host: they are clamped into range and a single warning is logged (`ClientDiagnostics options corrected: …`). Settings reload with appsettings changes.

Example: pilot on Android ≥ 1.0.18 only, failover still off:

```bash
ClientDiagnostics__Enabled=true
ClientDiagnostics__Platforms__Android__MinClientVersion=1.0.18
ClientDiagnostics__Platforms__Windows__Enabled=false
ClientDiagnostics__Platforms__macOS__Enabled=false
ClientDiagnostics__Platforms__iOS__Enabled=false
ClientDiagnostics__Platforms__Linux__Enabled=false
```

## 2. Phases

### Phase 1 – additive database migration

Pre-checks (production DB, read-only):

```sql
SELECT "MigrationId" FROM xgb_dashopnvpn."__EFMigrationsHistoryDashboardVpn" ORDER BY 1 DESC LIMIT 3;  -- expect 20261223215525_AddXrayNodeConfigToVpnServer on top
SELECT pg_size_pretty(pg_database_size(current_database()));                                         -- confirm free disk (see storage table)
```

Review the SQL, then apply it with the usual process (the backend also applies pending migrations at start; do it explicitly first):

```bash
cd backend
dotnet ef migrations script 20261223215525_AddXrayNodeConfigToVpnServer 20261227142410_AddClientDiagnostics \
  --project DataGateMonitor.DataBase/DataGateMonitor.DataBase.csproj \
  --startup-project DataGateMonitor/DataGateMonitor.csproj --context ApplicationDbContext -o up.sql
# review up.sql: 3 CREATE TABLE + 13 CREATE INDEX + 1 history INSERT, nothing else
psql "$PROD_URL" -1 -f up.sql
```

The statements only create new objects; they take no lock on existing tables. The previous backend binary ignores unknown tables, so it keeps running against the migrated database.

### Phase 2 – deploy backend, diagnostics and failover disabled

Deploy the build with no `ClientDiagnostics__*` variables. Version `1.0.3.156`, needs SharedModels `1.0.92` from nuget.org (publish first: branch `nuget/release/v1.0.92`).

### Phase 3 – validate legacy clients and existing endpoints

```bash
BASE=https://<backend>
curl -s -o /dev/null -w "%{http_code}\n" $BASE/api/base/healthcheck                                  # 200
curl -s -H 'X-Client-Name: android' -H 'X-Client-Version: 1.0.13' $BASE/api/v1/client-diagnostics/policy | jq .diagnosticsEnabled   # false
curl -s -X POST -H 'Content-Type: application/json' -d '{}' $BASE/api/v1/client-diagnostics/ingest | jq .status                        # "Disabled"
curl -s -o /dev/null -w "%{http_code}\n" -X POST -H 'Content-Type: text/plain' -H 'X-Crash-Process: x' -H 'X-Crash-Filename: y' --data 'a=b' $BASE/api/v1/mobile/crash-ingest   # unchanged behaviour
```

Check that login, token refresh, server list, `.ovpn` issuance and a real connection from each platform still work, and that crash reports keep arriving (`SELECT count(*) FROM xgb_dashopnvpn."MobileCrashReports" WHERE "CreateDate" > now() - interval '1 hour'`).

### Phase 4 – enable ingestion for pilot client versions

Set `ClientDiagnostics__Enabled=true` plus the platform/version gates from the example. Old clients are unaffected: they never call the endpoints. Watch (section 4) for an hour before widening.

### Phase 5 – baseline telemetry, reconnect behaviour unchanged

Keep `AutomaticFailoverEnabled=false`. Let clients ship diagnostics for at least 7 days. Review `GET …/admin/summary`, `/versions`, `/servers`, `/failures`. Decide thresholds from data, not from the defaults.

### Phase 6 – limited automatic failover

Only when Phase 5 shows enough independent installations per platform (see availability thresholds):

```bash
ClientDiagnostics__Policy__AutomaticFailoverEnabled=true
ClientDiagnostics__Platforms__Android__AutomaticFailoverEnabled=true   # per platform
ClientDiagnostics__Platforms__Android__MinClientVersion=1.0.20         # builds that implement the policy
ClientDiagnostics__Policy__PolicyVersion=2
```

Raise `PolicyVersion` whenever behavioural values change. Clients re-read the policy within `PolicyCacheSeconds` (1 h).

### Phase 7 – gradual expansion

Widen platform by platform / version by version. After each step compare, for the same period, `connectionSuccessRate`, `failoverSuccessRate`,
`allServersFailedCount`, `recoveryBudgetExhaustedCount` and `averageRecoveryDurationMs` against the Phase 5 baseline. Stop widening if the success rate
falls or `AllServersFailed` rises.

## 3. Storage estimate (measured row sizes, assumed volumes)

Measured on a disposable PostgreSQL 17: 200,000 reports + 160,000 attempts, realistic columns, 10 % of reports with a 3-entry timeline, `VACUUM ANALYZE`:

| Table | per row, heap+TOAST | per row, indexes | total per row | indexes |
|---|---|---|---|---|
| ClientDiagnosticReports | ≈ 320 B | ≈ 380 B | **≈ 700 B** | 7 (PK, unique ReportId, ReceivedAt, Session+Seq, Server+Time, Platform+Version+Time, Event+Time, FailureReason+Time; 3 are partial) |
| ClientConnectionAttempts | ≈ 140 B | ≈ 180 B | **≈ 320 B** | 5 |

Assumptions: **10 reports/day/active installation** (start, connect request, establish, a few network events, disconnect), 0.8 attempt rows per report
(≈ 960 B per report incl. attempts), retention 30 days, `successfulSessionSampleRate=1.0`.

| Active installations | reports/day | rows retained (30 d) | steady-state size | insert rate (avg) |
|---|---|---|---|---|
| 1,000 | 10 k | 300 k | ≈ 0.3 GB | 0.1 /s |
| 10,000 | 100 k | 3 M | ≈ 2.9 GB | 1.2 /s |
| 100,000 | 1 M | 30 M | ≈ 29 GB | 12 /s |

For scale: the production copy shows ≈ 99 distinct users with sessions in 30 days and ≈ 126 in 90 days, so the 1,000 tier is ~10× headroom.
At 100,000 installations reduce volume first (sampling `0.2` → ≈ 5.5 GB, 14-day retention → ≈ 14 GB, or both) before considering partitioning.
TimescaleDB *is* present in the production copy, but no partitioning/hypertable is introduced: at ≤ 12 inserts/s and 30-day retention the batched
`DELETE`s are cheap, and nothing measured justifies new infrastructure. Revisit if a table exceeds ~50 GB or cleanup cannot keep up
(`ReportsDeleted` of a run equals `BatchSize × MaxBatchesPerRun` every time).

## 4. Post-deployment monitoring

Log lines / metrics (Meter `DataGateMonitor.ClientDiagnostics`): `client_diagnostics_reports{status,code}`, `client_diagnostics_requests_rejected{http_status}`,
`client_diagnostics_retention_deleted{table}`. Alert on: `status="RetryLater"` > 0 for 10 min; 429 rate > 5 % of requests; retention warning lines
`Client diagnostics retention run failed`; table size growth beyond the table above.

Read-only SQL (replace the schema if different; all queries are bounded by time):

```sql
-- ingest volume and error mix, last hour
SELECT date_trunc('minute', "ReceivedAtUtc") m, count(*) FROM xgb_dashopnvpn."ClientDiagnosticReports"
WHERE "ReceivedAtUtc" > now() - interval '1 hour' GROUP BY 1 ORDER BY 1;

-- delivery delay (client time vs receipt), last day: how stale are offline uploads?
SELECT percentile_cont(array[0.5,0.95,0.99]) WITHIN GROUP (ORDER BY extract(epoch FROM "ReceivedAtUtc" - "OccurredAtUtc"))
FROM xgb_dashopnvpn."ClientDiagnosticReports" WHERE "ReceivedAtUtc" > now() - interval '1 day';

-- session outcomes, 7 days (same rule as the API: established > policy > failed > cancelled > incomplete)
WITH s AS (
  SELECT "ConnectionSessionId",
    max(("EventType" IN ('ConnectionEstablished','TunnelEstablished'))::int) est,
    max(("EventType" IN ('AuthenticationFailed','SubscriptionRequired','QuotaExceeded','AccessRevoked','PermissionDenied'))::int) pol,
    max(("EventType" IN ('ConnectionFailed','AllServersFailed','NoEligibleServers','ServerSelectionFailed','ConfigurationFailed','RecoveryBudgetExhausted','EngineExited','EngineUnresponsive','AdapterCreationFailed','RouteConfigurationFailed','DnsConfigurationFailed'))::int) fail,
    max(("EventType" IN ('UserCancelled','UserDisconnected','ApplicationStopped'))::int) ended
  FROM xgb_dashopnvpn."ClientDiagnosticReports"
  WHERE "OccurredAtUtc" > now() - interval '7 days' AND "ConnectionSessionId" IS NOT NULL GROUP BY 1)
SELECT CASE WHEN est=1 THEN 'Established' WHEN pol=1 THEN 'PolicyRejected' WHEN fail=1 THEN 'Failed' WHEN ended=1 THEN 'Cancelled' ELSE 'Incomplete' END outcome, count(*)
FROM s GROUP BY 1 ORDER BY 2 DESC;

-- top failure reasons per platform/version, 7 days (infrastructure only)
SELECT "Platform", "ClientVersion", "FailureReason", count(*)
FROM xgb_dashopnvpn."ClientDiagnosticReports"
WHERE "OccurredAtUtc" > now() - interval '7 days' AND "FailureReason" IS NOT NULL
  AND "FailureReason" NOT IN ('UserCancelled','ApplicationShutdown','QuotaExceeded','SubscriptionRequired','AccessRevoked','AuthenticationFailed','PermissionDenied')
GROUP BY 1,2,3 ORDER BY 4 DESC LIMIT 20;

-- per-server attempt outcome, 7 days
SELECT "ServerId", count(*) FILTER (WHERE "Result"='Succeeded') ok, count(*) FILTER (WHERE "Result"='Failed') failed
FROM xgb_dashopnvpn."ClientConnectionAttempts" WHERE "OccurredAtUtc" > now() - interval '7 days' AND "ServerId" IS NOT NULL
GROUP BY 1 ORDER BY failed DESC LIMIT 20;

-- table sizes and cleanup lag
SELECT relname, pg_size_pretty(pg_total_relation_size(oid)) FROM pg_class
WHERE relname IN ('ClientDiagnosticReports','ClientConnectionAttempts');
SELECT min("ReceivedAtUtc") oldest FROM xgb_dashopnvpn."ClientDiagnosticReports";   -- should stay within ReportRetentionDays + 1 h
```

## 5. Rollback

| Situation | Action | Data |
|---|---|---|
| Stop collecting | `ClientDiagnostics__Enabled=false` (hot reload, no restart needed with appsettings; env vars need a restart). Clients get `Disabled`, drop their queues and stop; policy answers `diagnosticsEnabled=false`, failover false. | kept until retention |
| Stop only failover | `ClientDiagnostics__Policy__AutomaticFailoverEnabled=false` (and per-platform). Clients revert to legacy reconnect after `PolicyCacheSeconds` (≤ 1 h; lower it before the rollout if you need faster). | kept |
| Stop cleanup | `ClientDiagnostics__Retention__CleanupEnabled=false` | kept |
| Stop one platform / old versions | `…Platforms__<P>__Enabled=false` or raise `MinClientVersion` | kept |
| Backend binary rollback | Deploy the previous image. | The previous version never references the new tables; **no schema rollback needed**. New clients get 404 on all three routes and fall back to legacy behaviour (see API doc 6). |
| Remove the feature entirely (optional, destructive, not needed to disable it) | `psql -1 -f down.sql` (generated with `dotnet ef migrations script 20261227142410_AddClientDiagnostics 20261223215525_AddXrayNodeConfigToVpnServer`): three `DROP TABLE`, one history `DELETE` | diagnostics data lost; business data untouched |

Database compatibility after application rollback: migration only adds objects, so both the new and the previous binary run on the migrated database. The Down migration (verified on a disposable database: up → down → up, existing tables untouched) is never required.

## 6. Verification performed (disposable database only)

See the test summary in the delivery notes: unit + SQLite + PostgreSQL integration tests, migration up/down/up, model/snapshot sync (`has-pending-model-changes`).
