# Client diagnostics: architecture, database findings, limitations

## 1. Architecture

```
client ──POST ingest/batch──► ClientDiagnosticsController (anonymous, HTTPS, rate limit, bounded read, depth-limited parse)
                                   │
                                   ▼
                     ClientDiagnosticReportValidator (allowlist, denylist, canonical enums, redaction)
                                   │
                                   ▼
                     ClientDiagnosticsIngestService ──► ClientDiagnosticReports / ClientConnectionAttempts
                       (pre-check, batch fast path, per-report slow path on unique violation → Duplicate)
client ──GET policy──► ClientDiagnosticsPolicyService (options + per-platform/version rollout; read-only)
admin  ──GET …/admin/*──► ClientDiagnosticsAdminController → ClientDiagnosticsAnalyticsService (+ AvailabilityClassifier)
ClientDiagnosticsRetentionBackgroundService → ClientDiagnosticsRetentionService (batched ExecuteDelete)
```

Key decisions: wire values are strings so future values are accepted; the unique `ReportId` index is the idempotency guard; storage failure is `RetryLater`/503 so clients keep their queue; disabled ingestion answers `Disabled` so clients drop theirs; the backend never blocks or disables servers (availability categories are observational); nothing existing is modified.

Privacy: typed allowlisted fields only; no raw IP (only a country from GeoLite, skipped for reports uploaded through the VPN); no tokens, configs or free-form logs; sensitive property names reject the whole report; descriptive strings are redacted when they look like emails, IPs, JWTs or long hex/base64.

## 2. Production database findings (read-only copy, 2026-12-23)

* Schema `xgb_dashopnvpn`, PostgreSQL 17 with TimescaleDB 2.30.2, history table `__EFMigrationsHistoryDashboardVpn`.
* Server-side sessions (`VpnServerClients`): 7 d 78,464 (69 users, 38,427 under 30 s); 30 d 433,748 (99 users, 217,277 under 30 s); 90 d 986,774 (126 users). Duration p50/p95/p99 (30 d) = 30 s / 194 s / 671 s.
* 409,697 rows (30 d) have ≥ 3 sessions on one server within 10 min; 33,708 consecutive sessions switched servers within 10 min. These hint at flapping but cannot say why: failed attempts never reach the server tables.
* Event-log platform is null in most rows (11,015 of ≈ 14.1 k), so per-platform server-side numbers are estimates.
* `VpnServerStatusLogs` holds only 1,167 rows for 248 servers; `VpnServers` already has `IsOnline`, `IsAvailableByExternalProbe`, `ExternalProbeSummary`. The new tables reference `ServerId` without a foreign key, so no existing table is altered.
* Largest tables: `VpnDnsQueryLogs` 4.7 GB, `VpnServerClients` 775 MB, `VpnServerEventLogs` 566 MB. Planned growth (section 3 of the rollout doc) is small by comparison at the current user count.
* Crash report findings: see `crash-reports-findings.md`.

## 3. Database objects

Tables `ClientDiagnosticReports` (unique `ReportId`; indexes on received time, partial session+sequence, partial server+time, platform+version+time, event+time, partial reason+time) and `ClientConnectionAttempts` (cascade FK only to the reports table; partial server+time, received time, partial attempt id). A third table `ClientDiagnosticServerAvailabilitySnapshots` stores server availability history (section 5). `ClientConnectionAttempts.AttemptId` has a **partial unique** index (`WHERE "AttemptId" IS NOT NULL`). Migration `20261227163752_AddClientDiagnostics` (3 tables, 13 indexes) is create-only.

## 4. Known limitations

* SharedModels 1.0.92 is not published: the backend does not restore from nuget.org until it is (branch `nuget/release/v1.0.92`). Verification used a scratch copy with a local feed.
* ASN is populated only when the operator supplies a MaxMind ASN `.mmdb` (`Network:AsnDatabasePath`); nothing is downloaded. The reading path against a real `.mmdb` is not covered by tests (no database file in the repo); missing/corrupt file is covered. Country/ASN come from the upload address with Low confidence, skipped for delayed uploads and for uploads through the VPN.
* Attempt de-duplication is enforced by the database (partial unique index); collisions drop only the known attempt.
* Availability history exists only from the moment the snapshot service is deployed; earlier ranges are `Unknown` (the existing monitoring keeps only the current probe result). Probe results are available only for servers with availability monitoring enabled.
* Admin version and network endpoints run per-bucket queries (top 40); percentiles use skip/take. The summary is heavier than before (28 queries, ~520 ms on 100k reports) because sessions are judged on all their reports.
* Availability confidence is never High; anonymous reports do not count toward installation thresholds.
* PostgreSQL integration tests run only when `DATAGATE_TEST_PG_ADMIN_CONNECTION` points at a disposable server (otherwise skipped).
* Server-side data cannot show attempts that never reached a VPN server, so historic failure rates cannot be reconstructed.

## 5. Historical server availability (added design)

Findings: `VpnServers` keeps only the **current** `IsOnline`, `IsAvailableByExternalProbe`, `ExternalProbeCheckedAtUtc`, overwritten on every probe; `VpnServerStatusLog` is OpenVPN process status, not an RF probe history. So a past range could previously only be judged by today's state.

Design (additive, observational): table `ClientDiagnosticServerAvailabilitySnapshots(VpnServerId, ObservedAtUtc, IsOnline, MonitoringEnabled, ProbeAvailable, ProbeCheckedAtUtc, IsDeleted)`, no FK. `ClientDiagnosticsAvailabilitySnapshotBackgroundService` (only when diagnostics and `Availability:SnapshotEnabled` are on) reads `VpnServers` every `SnapshotIntervalMinutes` (5) and writes a row **only on change** plus a heartbeat every `SnapshotHeartbeatHours` (6). It never writes to `VpnServers` and never changes monitoring or server status.

Evaluation (`ClientDiagnosticsServerHistory.Evaluate`, pure): each snapshot holds until the next one, at most 2 x heartbeat; deleted rows are ignored; a probe result counts only if monitoring was enabled and the probe was at most `ProbeStaleAfterMinutes` (60) old at observation time; coverage below `MinHistoryCoverage` (0.5) leaves the booleans unknown; "unavailable" needs a share of at least `HistoricalUnavailableShare` (0.5). `CurrentFallback` applies only when the range ends within `CurrentFallbackWindowMinutes` of now and the probe is fresh. Confidence is never High.

Storage impact: change-only rows are a few hundred per day for hundreds of servers (about 100 bytes per row plus indexes); retention follows `ReportRetentionDays`.

## 6. Admin analytics query counts (disposable PostgreSQL 17, 25 servers, 100,000 reports, 7-day range)

| Endpoint | Before | After |
|---|---|---|
| `GET admin/servers` | 401 SQL queries, 3375 ms | 10 queries, 240 ms |
| `GET admin/summary` | 26 queries, 311 ms | 28 queries, 520 ms (sessions now judged on all their reports) |

The list uses grouped queries over all selected server ids (counts, ASN, country, stage, reason, failover, metadata, snapshots), so the count does not grow with the number of servers (regression test: at most 14, identical for 3 and 20 servers).
