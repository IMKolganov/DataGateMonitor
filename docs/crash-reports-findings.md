# Existing crash reports: investigation findings

Read-only analysis of a production database copy dated 2026-12-23 (SELECT only, aggregates, no payload text reproduced).
**Nothing was reprocessed, and neither the crash ingestion endpoints nor `CrashReportParser` were changed by the client-diagnostics work.**

## 1. Volumes

| Source | Total | Failed to parse |
|---|---|---|
| Mobile (`MobileCrashReports`) | 28,693 | 18,693 (65 %) |
| Windows | 83,628 | 49 |

Mobile, by window: 7 d 307 reports (99 failed), 30 d 2,043 (939), 90 d 12,607 (6,035).
Windows, by window: 7 d 347 (0 failed), 30 d 4,196 (1), 90 d 45,473 (3).
Mobile failure rate by month (2026): Jun 696/1,118; Jul 4,479/4,968; Aug 4,117/4,678; Sep 3,704/5,913; Oct 2,260/6,262; Nov 2,679/3,897; Dec 758/1,776.

## 2. Root cause of mobile parse failures (confirmed)

All 6,035 failed mobile reports of the last 90 days contain a header line whose **value is empty**: `event_info=` (6,032), `server=` (2,038), `message=` (3).
`CrashReportParser` returns `IsParsed=false` when the `=` is the last character of the line (`separatorIndex == line.Length - 1`).
No parsed report has such a line, so this single rule explains 100 % of the 90-day failures. Failed files are almost all `nonfatal_*.txt` (18,690 vs 3 `fatal_*`), payloads start with `timestamp_utc=` and average ≈ 1.5 KB. The data is therefore **not corrupt**; it is rejected for an optional field being empty.

### Proposed fix (separate change, backward compatible)

1. Treat `key=` with an empty value as a present key with a `null` value instead of a parse failure; keep splitting on the first `=` only.
2. Keep failing for genuinely structural problems (no `=` at all in a header line, missing `timestamp_utc`).
3. Add parser tests for each empty-value header and for values that themselves contain `=`.
4. Do not change what is stored in `PayloadRaw`.

### Optional reprocessing (not executed)

A reviewed, one-off, batched job restricted to `ParseStatus = 'failed'`, re-parsing from `PayloadRaw`, updating only parse result columns, with `LIMIT` per batch, a dry-run mode that prints counts per outcome, and a backup of the affected ids first. Expected recovery: ≈ 18.7 k mobile rows. Run only after the parser fix is released and reviewed.

## 3. Other findings

**Mobile, benign noise.** The top parsed report is `OpenVpn3Service.command_dropped` (IllegalStateException, kind nonfatal). 1,086 of the 1,089 in the last 30 days carry reason `already_idle`: the engine was already idle when a command arrived. Suggest the client logs it at debug level or reports it once per session. 953 mobile reports carry no `app_version`, which hinders grouping by build (version 1.0.17 accounts for 996).

**Windows (30 d, 4,196 reports).**

| Message | Count | Note |
|---|---|---|
| "Client lifetime is canceled." (`HomeController.EnsureConnected`, `InvalidOperationException`) | 2,534 | expected cancellation during disconnect/shutdown; 631 same-minute bursts of ≥ 3 (max 6) |
| "No process is associated with this object" | 784 | engine process already gone |
| "Engine already started." | 149 | double start |
| "Engine exited with non-zero code: -1" | 136 | real engine failures |
| `HttpRequestException` (host unknown) | 83 | DNS/offline |
| "Request failed: 401" | 59 | expired token |

16 payloads were exact duplicates. Native C++ engine reports live under the `.win.engine` process (123 rows).
Recommendation for the client: do not report expected cancellations, deduplicate bursts on the client (same message within a minute), and report DNS/offline errors through the new connection diagnostics (`NetworkUnavailable`, `DnsResolutionFailed`) where they can be separated from real crashes.

## 4. Relation to client diagnostics

Crash reports carry unhandled exceptions; they do not describe connection attempts, server selection or failover. The new telemetry covers those and never replaces the crash endpoints. Server-side tables (`VpnServerClients` etc.) only see sessions that reached a VPN server, which is why failed attempts were invisible before.
