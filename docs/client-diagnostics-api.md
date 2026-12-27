# Client diagnostics API (for client developers)

Audience: whoever implements diagnostics in the Android, Windows, macOS, iOS and Linux clients.
Backend: `DataGateMonitorBackend` branch `feat/client-diagnostics`, SharedModels **1.0.92** (not yet published to nuget.org).
Machine-readable contract: [`client-diagnostics-openapi.json`](client-diagnostics-openapi.json) (OpenAPI 3.0.3) and
[`client-diagnostics-report.schema.json`](client-diagnostics-report.schema.json) (JSON Schema 2020-12 of one report).

> **The feature is additive and OFF by default.** Old clients send nothing new and keep working. A client must treat *every*
> diagnostics call as best effort: a failure must never block login, token refresh, server list, config download or connecting.

## 1. Endpoints

| Method | URL | Auth | Purpose |
|---|---|---|---|
| POST | `/api/v1/client-diagnostics/ingest` | anonymous (Bearer optional) | one report |
| POST | `/api/v1/client-diagnostics/batch` | anonymous (Bearer optional) | 1..50 reports |
| GET  | `/api/v1/client-diagnostics/policy` | anonymous | read diagnostics + reconnection policy |

Admin analytics (`GET /api/v1/client-diagnostics/admin/...`: `summary`, `reports`, `reports/{id}`, `sessions/{id}`, `servers`,
`servers/{id}`, `failures`, `failover`, `versions`, `network-availability`, `timeseries`) require the `Admin` role and are not
for clients.

### Headers

| Header | Required | Notes |
|---|---|---|
| `Content-Type: application/json` | yes (POST) | UTF-8. |
| `X-Client-Name`, `X-Client-Version` | **recommended, not required here** | The global client-identity rule is not enforced for these endpoints while `ClientIdentity:Enforce=false`. Send them anyway: the policy endpoint uses them for per-platform rollout. Names: `android`, `windows`, `mac`, `ios`, `linux`. |
| `Authorization: Bearer <access token>` | optional | When valid, the report is linked to the user id **from the signed token**. An expired/invalid token is treated as anonymous, never as an error. Never refresh a token just to send diagnostics. |

Never send a `userId`: it is ignored. Use HTTPS (plain HTTP is rejected with 400).

## 2. Report contract (schemaVersion 1)

Required: `schemaVersion` (=1), `reportId`, `occurredAtUtc`, `eventType`, `client.platform`, `client.version`.
Everything else is optional. Unknown JSON properties are ignored (and not stored), so newer clients can add fields safely.
Property names are camelCase. Enum-like fields are **strings**; unknown values are accepted (see 5).

```jsonc
{
  "schemaVersion": 1,
  "reportId": "uuid",                 // idempotency key
  "connectionSessionId": "uuid",      // optional
  "attemptId": "uuid",                // optional
  "sequenceNumber": 12,               // optional, 0..1,000,000
  "installationId": "string",         // optional, 8-64 chars [A-Za-z0-9_-]
  "occurredAtUtc": "2026-12-27T10:15:00Z",
  "eventType": "FailoverSucceeded",
  "severity": "Warning",              // Debug|Info|Warning|Error|Critical, default Info
  "client":     { "platform": "Android", "version": "1.0.13", "buildNumber": "123", "osVersion": "16",
                  "architecture": "arm64", "deviceModel": "SM-S928B", "engineVersion": "3.11.8" },
  "network":    { "type": "WiFi", "internetAvailable": true, "backendAvailable": true, "networkChanged": false,
                  "ipv4Available": true, "ipv6Available": false, "uploadedThroughVpn": false },
  "connection": { "serverId": 45, "protocol": "OpenVPN", "transport": "WSS", "selectionMode": "Automatic",
                  "connectedDurationMs": 429000 },
  "failure":    { "stage": "WebSocket", "reason": "ConnectionReset", "nativeErrorCode": 104, "userInitiated": false },
  "recovery":   { "sameServerAttempts": 2, "alternativeServerAttempts": 1, "recovered": true,
                  "originalServerId": 45, "newServerId": 51, "durationMs": 20000 },
  "attempts": [ { "attemptId": "uuid", "serverId": 45, "protocol": "OpenVPN", "transport": "WSS", "stage": "TCP",
                  "result": "Failed", "reason": "TcpTimeout", "durationMs": 5000 } ],
  "timeline": [ { "offsetMs": 0, "eventType": "ConnectionLost", "stage": "WebSocket", "reason": "ConnectionReset", "serverId": 45 } ]
}
```

Design notes versus the first sketch: server data lives in `connection` (current server) and `recovery` (old/new) instead of being
repeated; per-server work is in `attempts[]`; `timeline[]` is a compact ordered list of typed events, never text.
The user's choice of server is not "needed"; `serverId` may be absent for startup, login and server-list failures.

### Field limits and defaults

| Field | Limit |
|---|---|
| request body | 512 KiB; one report 32 KiB (UTF-8, compact JSON); JSON depth 8 |
| batch | 1..50 reports |
| `timeline` | max 50 entries; `offsetMs` 0..86,400,000 |
| `attempts` | max 20 entries; `result` required: `Succeeded`, `Failed`, `Cancelled`, `Skipped` |
| enum-like strings | `^[A-Za-z0-9_.-]{1,48}$` |
| `client.version`, `buildNumber`, `architecture` | ≤ 32 chars; `osVersion`, `deviceModel`, `engineVersion` ≤ 64 |
| descriptive strings | letters, digits, space and `._+-(),/:;#~` only; values that look like e-mails, IPv4 addresses, JWTs or long hex/base64 blobs are replaced by `[redacted]` |
| `serverId`, ids | 0 .. 2,147,483,647; durations 0..30 days in ms |
| `occurredAtUtc` | ≤ 10 min in the future, ≤ 30 days old (else `InvalidTimestamp` / `TooOld`) |
| `severity` default | `Info` |

All limits are server-configurable downward; `GET policy` returns `maxBatchReports` and `maxReportBytes`.

## 3. Responses and retry rules

### Single report (`POST ingest`)

| HTTP | Body `status` | Meaning | Client action |
|---|---|---|---|
| 200 | `Accepted` | stored durably | delete from queue |
| 200 | `Duplicate` | already stored | delete from queue |
| 200 | `Disabled` | server has diagnostics off | **drop the whole queue**, stop sending, re-read the policy later (≥ `policyCacheSeconds`) |
| 400 | `Rejected` + `code` | invalid report | delete (retrying cannot help); fix the client |
| 413 | `Rejected` (`TooLarge`) | payload too large | delete; shrink |
| 429 | `RetryLater` | rate limited | keep; wait `Retry-After` seconds |
| 503 | `RetryLater` | temporary storage/server problem | keep; wait `Retry-After` seconds |

### Batch (`POST batch`)

Body: `{ "schemaVersion": 1, "reports": [ ... ] }`. Response `200`:

```json
{ "accepted": 2, "duplicates": 1, "rejected": 1, "retryLater": 0, "disabled": false,
  "results": [
    { "reportId": "…", "status": "Accepted" },
    { "reportId": "…", "status": "Duplicate" },
    { "reportId": "…", "status": "Rejected", "code": "InvalidTimestamp", "message": "occurredAtUtc is in the future." },
    { "reportId": "…", "status": "Accepted" } ] }
```

`results[i]` answers `reports[i]`. Rules:

* One bad report never affects the others. Delete `Accepted`, `Duplicate` and `Rejected`; keep only `RetryLater`.
* If **every** report is `RetryLater` the HTTP status is 503 with `Retry-After`; mixed outcomes are 200.
* Request-level problems (invalid JSON, bad size, rate limit) use 400 / 413 / 429 for the whole request.
* `"disabled": true` with an empty `results` means diagnostics are off: drop the queue.
* A report is acknowledged only after it is committed to the database. `Accepted` is returned for the first occurrence that was stored; a repeat of the same `reportId` inside the same batch is `Duplicate` **only after** that first copy is durably stored. If storage fails, **every** occurrence of that `reportId` is `RetryLater` (nothing is lost). If a repeat carries a different payload than the stored one, it is still `Duplicate` but with `code: "ConflictingPayload"`: the first copy wins, never resend it with a changed body under the same id.
* `retryAfterSeconds` is always a positive integer ≤ 3600. In a mixed batch each `RetryLater` item keeps its own delay; when the whole batch is retryable the HTTP `Retry-After` header carries the longest one (same 3600 s cap). 429 uses the same bound.
* `reportId` is echoed in every status (also `Rejected` and in the `Disabled` answer) whenever it is a valid GUID; an invalid id in one item never changes the answers of the others.
* `attemptId` is unique in the database. A report that contains an already-known attempt is **still stored** (the known attempt is not counted twice); it is never answered `Duplicate` because of an attempt collision.

Reject codes: `UnsupportedSchemaVersion`, `InvalidReportId`, `InvalidField`, `MissingField`, `InvalidTimestamp`, `TooOld`, `TooLarge`,
`TooManyTimelineEntries`, `SensitiveField`, `DiagnosticsDisabled`, `PlatformDisabled`, `ConnectionReportsDisabled`,
`FailureReportsDisabled`, `StorageUnavailable`, `ConflictingPayload` (on `Duplicate` only).

### Offline queue

* Persist every report **before** the first send attempt (SQLite / file), with its `reportId`. Reuse the same `reportId` on every retry.
* Send in batches ≤ `maxBatchReports`, oldest first. Backoff: honour `Retry-After`; otherwise 30 s, 1 m, 2 m … capped at 15 min, ±20 % jitter.
* Cap the queue (suggested 500 reports / 1 MiB); drop oldest first. Drop reports older than 30 days (the server rejects them: `TooOld`).
* Upload only when the app is in the foreground or at the next start; never wake the device just for diagnostics.
* A diagnostics request must have a short timeout (≤ 10 s) and must never run on the connect path.

## 4. Identifier lifecycles

| Id | Created | Lives until | Notes |
|---|---|---|---|
| `installationId` | first run, random UUID | user resets it / reinstall | pseudonymous, never derived from hardware, never an advertising id; provide a reset |
| `connectionSessionId` | the user (or auto-reconnect logic) starts a logical connection: press *Connect* | the connection finally ends (user disconnect, terminal failure, app stop) | **retries, reconnects and failovers stay in the same session** |
| `attemptId` | every concrete try against one server | that try ends | a reconnect to the same server is a new attempt |
| `reportId` | every event, once | forever (idempotency key) | never regenerate on retry |
| `sequenceNumber` | per session, starts at 1, +1 per report | session end | lets the backend order late/out-of-order reports |

Events with no session or no server (app start, login failure, server-list failure, backend unreachable) simply omit those ids.

## 5. Enum values (wire strings, case-sensitive, send exactly these)

Unknown values are **accepted** and stored (analytics counts them as "other"), so a newer client can introduce values safely.

* `eventType`: ApplicationStarted, ApplicationRecoveredAfterUnexpectedExit, ConnectionRequested, ServerSelectionStarted, ServerSelected,
  ServerSelectionFailed, ConfigurationRequested, ConfigurationReceived, ConfigurationFailed, ConnectionAttemptStarted,
  ConnectionAttemptFailed, ConnectionEstablished, ConnectionFailed, TunnelEstablished, TunnelUnresponsive, TunnelRecovered, ConnectionLost,
  ConnectionRestored, ReconnectStarted, ReconnectSucceeded, ReconnectFailed, FailoverStarted, FailoverSucceeded, FailoverFailed,
  AllServersFailed, NoEligibleServers, RecoveryBudgetExhausted, NetworkLost, NetworkRestored, NetworkChanged, EngineStarted, EngineStopped,
  EngineExited, EngineUnresponsive, PermissionDenied, AdapterCreationFailed, RouteConfigurationFailed, DnsConfigurationFailed,
  UserDisconnected, UserCancelled, ApplicationStopped, AuthenticationFailed, SubscriptionRequired, QuotaExceeded, AccessRevoked,
  DiagnosticSnapshot, NonFatalError
* `failure.stage`: Unknown, Application, Authentication, Backend, ServerSelection, ConfigurationDownload, DNS, TCP, UDP, TLS, WebSocket,
  VPNHandshake, Tunnel, Routing, Adapter, Engine, HealthCheck, Recovery
* `failure.reason`: Unknown, NetworkUnavailable, NetworkChanged, DnsResolutionFailed, TcpTimeout, ConnectionRefused, ConnectionReset,
  TlsHandshakeFailed, WebSocketHandshakeFailed, VpnHandshakeTimeout, TunnelUnresponsive, EngineExited, BridgeDisconnected,
  AuthenticationFailed, CertificateRejected, PermissionDenied, AdapterCreationFailed, RouteConfigurationFailed, DnsConfigurationFailed,
  ProcessTerminated, BackendUnavailable, ServerListUnavailable, ConfigurationDownloadFailed, NoEligibleServers, QuotaExceeded,
  SubscriptionRequired, AccessRevoked, UserCancelled, ApplicationShutdown, AllServersFailed, RecoveryBudgetExhausted
* `severity`: Debug, Info, Warning, Error, Critical
* `client.platform`: Android, Windows, macOS, iOS, Linux (matched case-insensitively and normalised)
* `network.type`: Unknown, WiFi, Cellular, Ethernet, VPN, Other, None
* `connection.protocol`: OpenVPN, Xray, Other · `connection.transport`: UDP, TCP, WSS, Other · `connection.selectionMode`: Automatic, Manual, Imported
* `attempts[].result`: Succeeded, Failed, Cancelled, Skipped

### How events are counted (so you report the right thing)

* **Established** session = a `ConnectionEstablished` or `TunnelEstablished` was reported.
* **Failed** session (infrastructure) = no tunnel and a terminal `ConnectionFailed`, `AllServersFailed`, `NoEligibleServers`, `ServerSelectionFailed`,
  `ConfigurationFailed`, `RecoveryBudgetExhausted`, `Engine*`/adapter/route/DNS failure event.
* **Policy rejection** = `AuthenticationFailed`, `SubscriptionRequired`, `QuotaExceeded`, `AccessRevoked`, `PermissionDenied`: *not* a transport failure.
* **Cancelled** = `UserCancelled`, `UserDisconnected`, `ApplicationStopped`. Always set `failure.userInitiated=true` for user actions and use the
  matching `reason` (`UserCancelled`, `ApplicationShutdown`).
* **Incomplete** = no terminal event received (yet). Not counted as failure.
* **Success rate** = established ÷ (established + failed). Report exactly one terminal event per session; per-server results go in `attempts[]`
  (a `ConnectionEstablished`/`ConnectionAttemptFailed` that carries an `attemptId` and a `connection.serverId` is also counted as one attempt automatically).
* Send `ConnectionLost`/`TunnelUnresponsive` with `connection.connectedDurationMs` for unexpected drops (used for duration percentiles).

## 6. Policy endpoint

`GET /api/v1/client-diagnostics/policy` (optional `?platform=android&clientVersion=1.0.13`; defaults come from `X-Client-Name` / `X-Client-Version`).

Default response (diagnostics on, failover off):

```json
{
  "schemaVersion": 1, "policyVersion": 1,
  "diagnosticsEnabled": true, "connectionReportsEnabled": true, "failureReportsEnabled": true,
  "automaticFailoverEnabled": false, "manualSelectionFailoverEnabled": false,
  "sameServerRetryCount": 2, "transportTimeoutMs": 5000, "vpnHandshakeTimeoutMs": 15000,
  "maxAlternativeServers": 3, "serverCooldownSeconds": 600, "maxRecoveryDurationSeconds": 60,
  "initialRecoveryDelaySeconds": 120, "maxRecoveryDelaySeconds": 900, "retryJitterPercent": 20,
  "policyCacheSeconds": 3600, "successfulSessionSampleRate": 1.0,
  "maxBatchReports": 50, "maxReportBytes": 32768
}
```

`importedProfilesAutoReplacementAllowed` is always `false` (additive field): a VPN profile the user imported manually is never replaced automatically, whatever the flags below say.

#### Failover flags (independent)

| `automaticFailoverEnabled` | `manualSelectionFailoverEnabled` | Client behaviour |
|---|---|---|
| false | false | legacy reconnect only (default) |
| true | false | automatic failover only when the app itself chose the server (auto / "best server" mode); a server the user picked by hand is never changed |
| false | true | failover (to an alternative) only for user-picked servers, with the user-visible notice; the auto mode keeps legacy behaviour |
| true | true | failover in both modes |

Imported profiles (`.ovpn` etc. added by the user) are excluded in all four rows. A missing or unparseable `clientVersion` does not satisfy a configured `MinClientVersion`.

(On a server where diagnostics are not enabled `diagnosticsEnabled` is `false`.) Cache the response for `policyCacheSeconds` (also sent as
`Cache-Control: private, max-age=…`), refresh at app start and when the cache expires. `successfulSessionSampleRate` is the fraction (0..1) of
*successful* sessions to report; failures are always reported.

### Client fallback when the policy cannot be read

| Result | Client behaviour |
|---|---|
| 200, valid JSON | use it; honour `schemaVersion` (ignore a policy with a higher major `schemaVersion` you do not understand) |
| 404 (old backend) | diagnostics **off**, failover **off**, legacy reconnect behaviour; retry in 24 h |
| 401 / 403 | same as 404 (the endpoint is anonymous, so this means a proxy/WAF issue); retry in 24 h |
| 429 | keep last cached policy (or legacy defaults), retry after `Retry-After` |
| 5xx, timeout, DNS/TLS error, unreachable | keep last cached policy if younger than 7 days, else legacy behaviour; retry with backoff (≥ 15 min) |

**The client must retain its legacy behaviour whenever it has no valid policy.** Automatic failover happens only when
`automaticFailoverEnabled=true` (or `manualSelectionFailoverEnabled=true` for a manually chosen server) *and* a valid policy is cached.
The policy never grants anything: it does not bypass authorization, quota, subscription, server eligibility or certificate rules, and
**imported VPN profiles must never be replaced automatically** (`selectionMode: "Imported"`). The backend never switches servers itself.

### Server-side network attribution (what the backend adds)

`country`/`asn` are derived from the **upload** address, never stored as an IP, and only when the report is uploaded within `Network.MaxAttributionDelayMinutes` (5) of `occurredAtUtc` and not through the VPN (`network.uploadedThroughVpn`). Otherwise the report gets `networkAttributionSource = "SkippedDelayedUpload"` / `"SkippedVpn"` and no country/ASN. ASN needs an operator-supplied MaxMind ASN database; without it `asn` stays `null`. Clients that know their own network should send it in the `network` block rather than rely on this.

## 7. Privacy: what you must not send

Diagnostics are typed and allow-listed. **Never** send: browsing history, visited domains, DNS queries, destination IPs, traffic contents,
tokens (access/refresh), passwords, private keys, certificates, complete OpenVPN/Xray configurations, Telegram credentials, MAC addresses,
IMEI, hardware serial numbers, advertising ids, SSIDs, arbitrary log text or stack traces. A report containing a property named like any of these
(`password`, `token`, `ssid`, `ip`, `domain`, `message`, `stacktrace`, `config`, `ovpn`, `url`, …) is **rejected whole** with `SensitiveField`.

The backend stores no source IP. It derives only a 2-letter country from the upload address (local GeoLite, low confidence, source recorded).
If the report may be uploaded **through the DataGate VPN**, set `network.uploadedThroughVpn=true` (or `network.type="VPN"`): the backend then skips
attribution, because the upload address would be the VPN exit and not the network where the failure happened.

## 8. Examples

Every example is a complete, valid request body (they are executed against the real validator in CI-style checks). Ids are illustrative; generate real UUIDs. Example 8 is the sketch from the design brief, completed.

### 1. Successful VPN connection

```json
{
  "schemaVersion": 1, "reportId": "11111111-0001-4000-8000-000000000001",
  "connectionSessionId": "8ae75657-7655-43ac-a355-c08f6900c520", "attemptId": "f88ea39b-cad8-494d-88b1-f258d7ae5e3b", "sequenceNumber": 4,
  "installationId": "9b1c5f0e-5a47-4c2a-9c77-0f1d2e3a4b5c",
  "occurredAtUtc": "2026-12-27T10:00:03Z", "eventType": "ConnectionEstablished", "severity": "Info",
  "client": { "platform": "Android", "version": "1.0.13", "buildNumber": "123", "osVersion": "16", "architecture": "arm64", "deviceModel": "SM-S928B" },
  "network": { "type": "WiFi", "internetAvailable": true, "backendAvailable": true },
  "connection": { "serverId": 45, "protocol": "OpenVPN", "transport": "WSS", "selectionMode": "Automatic" },
  "attempts": [ { "attemptId": "f88ea39b-cad8-494d-88b1-f258d7ae5e3b", "serverId": 45, "stage": "Tunnel", "result": "Succeeded", "durationMs": 2100 } ]
}
```

### 2. Failed initial connection

```json
{
  "schemaVersion": 1, "reportId": "11111111-0002-4000-8000-000000000002",
  "connectionSessionId": "3c0d6e2a-1b6f-4a43-8d1e-0a0b0c0d0e01", "attemptId": "4d1e7f3b-2c70-4b54-9e2f-1b1c1d1e1f02", "sequenceNumber": 3,
  "installationId": "9b1c5f0e-5a47-4c2a-9c77-0f1d2e3a4b5c",
  "occurredAtUtc": "2026-12-27T10:05:00Z", "eventType": "ConnectionFailed", "severity": "Error",
  "client": { "platform": "Android", "version": "1.0.13", "osVersion": "16" },
  "network": { "type": "Cellular", "internetAvailable": true, "backendAvailable": true },
  "connection": { "serverId": 45, "protocol": "OpenVPN", "transport": "WSS", "selectionMode": "Automatic" },
  "failure": { "stage": "VPNHandshake", "reason": "VpnHandshakeTimeout", "userInitiated": false },
  "attempts": [ { "attemptId": "4d1e7f3b-2c70-4b54-9e2f-1b1c1d1e1f02", "serverId": 45, "stage": "VPNHandshake", "result": "Failed", "reason": "VpnHandshakeTimeout", "durationMs": 15000 } ]
}
```

### 3. Network loss

```json
{
  "schemaVersion": 1, "reportId": "11111111-0003-4000-8000-000000000003",
  "connectionSessionId": "8ae75657-7655-43ac-a355-c08f6900c520", "sequenceNumber": 5,
  "occurredAtUtc": "2026-12-27T10:12:00Z", "eventType": "NetworkLost", "severity": "Warning",
  "client": { "platform": "Android", "version": "1.0.13" },
  "network": { "type": "None", "internetAvailable": false, "networkChanged": true },
  "connection": { "serverId": 45, "protocol": "OpenVPN", "transport": "WSS", "connectedDurationMs": 720000 },
  "failure": { "stage": "Application", "reason": "NetworkUnavailable", "userInitiated": false }
}
```

### 4. Network restoration

```json
{
  "schemaVersion": 1, "reportId": "11111111-0004-4000-8000-000000000004",
  "connectionSessionId": "8ae75657-7655-43ac-a355-c08f6900c520", "sequenceNumber": 6,
  "occurredAtUtc": "2026-12-27T10:12:09Z", "eventType": "NetworkRestored", "severity": "Info",
  "client": { "platform": "Android", "version": "1.0.13" },
  "network": { "type": "Cellular", "internetAvailable": true, "backendAvailable": true, "networkChanged": true, "ipv4Available": true, "ipv6Available": true }
}
```

### 5. Unexpected WSS disconnect

```json
{
  "schemaVersion": 1, "reportId": "11111111-0005-4000-8000-000000000005",
  "connectionSessionId": "8ae75657-7655-43ac-a355-c08f6900c520", "sequenceNumber": 7,
  "installationId": "9b1c5f0e-5a47-4c2a-9c77-0f1d2e3a4b5c",
  "occurredAtUtc": "2026-12-27T10:15:00Z", "eventType": "ConnectionLost", "severity": "Warning",
  "client": { "platform": "Android", "version": "1.0.13", "osVersion": "16" },
  "network": { "type": "WiFi", "internetAvailable": true, "backendAvailable": true },
  "connection": { "serverId": 45, "protocol": "OpenVPN", "transport": "WSS", "selectionMode": "Automatic", "connectedDurationMs": 429000 },
  "failure": { "stage": "WebSocket", "reason": "ConnectionReset", "nativeErrorCode": 104, "userInitiated": false }
}
```

### 6. Successful same-server reconnect

```json
{
  "schemaVersion": 1, "reportId": "11111111-0006-4000-8000-000000000006",
  "connectionSessionId": "8ae75657-7655-43ac-a355-c08f6900c520", "attemptId": "5e2f8a4c-3d81-4c65-8f30-2c2d2e2f3003", "sequenceNumber": 8,
  "occurredAtUtc": "2026-12-27T10:15:06Z", "eventType": "ReconnectSucceeded", "severity": "Info",
  "client": { "platform": "Android", "version": "1.0.13" },
  "connection": { "serverId": 45, "protocol": "OpenVPN", "transport": "WSS", "selectionMode": "Automatic" },
  "recovery": { "sameServerAttempts": 1, "alternativeServerAttempts": 0, "recovered": true, "originalServerId": 45, "newServerId": 45, "durationMs": 6000 },
  "attempts": [ { "attemptId": "5e2f8a4c-3d81-4c65-8f30-2c2d2e2f3003", "serverId": 45, "stage": "Tunnel", "result": "Succeeded", "durationMs": 2400 } ]
}
```

### 7. Failed same-server reconnect

```json
{
  "schemaVersion": 1, "reportId": "11111111-0007-4000-8000-000000000007",
  "connectionSessionId": "8ae75657-7655-43ac-a355-c08f6900c520", "attemptId": "6f309b5d-4e92-4d76-9041-3d3e3f404104", "sequenceNumber": 9,
  "occurredAtUtc": "2026-12-27T10:15:20Z", "eventType": "ReconnectFailed", "severity": "Warning",
  "client": { "platform": "Android", "version": "1.0.13" },
  "connection": { "serverId": 45, "protocol": "OpenVPN", "transport": "WSS", "selectionMode": "Automatic" },
  "failure": { "stage": "TCP", "reason": "TcpTimeout", "userInitiated": false },
  "recovery": { "sameServerAttempts": 2, "alternativeServerAttempts": 0, "recovered": false, "originalServerId": 45, "durationMs": 14000 },
  "attempts": [ { "attemptId": "6f309b5d-4e92-4d76-9041-3d3e3f404104", "serverId": 45, "stage": "TCP", "result": "Failed", "reason": "TcpTimeout", "durationMs": 5000 } ]
}
```

### 8. Successful alternative-server failover

```json
{
  "schemaVersion": 1, "reportId": "ca043c14-029c-47ac-95d8-23b24d931052",
  "connectionSessionId": "8ae75657-7655-43ac-a355-c08f6900c520", "attemptId": "f88ea39b-cad8-494d-88b1-f258d7ae5e3b", "sequenceNumber": 12,
  "installationId": "9b1c5f0e-5a47-4c2a-9c77-0f1d2e3a4b5c",
  "occurredAtUtc": "2026-12-27T10:15:00Z", "eventType": "FailoverSucceeded", "severity": "Warning",
  "client": { "platform": "Android", "version": "1.0.13", "buildNumber": "123", "osVersion": "16", "architecture": "arm64", "deviceModel": "SM-S928B", "engineVersion": "3.11.8" },
  "network": { "type": "WiFi", "internetAvailable": true, "backendAvailable": true, "networkChanged": false, "ipv4Available": true, "ipv6Available": false },
  "connection": { "serverId": 51, "protocol": "OpenVPN", "transport": "WSS", "selectionMode": "Automatic" },
  "failure": { "stage": "WebSocket", "reason": "ConnectionReset", "nativeErrorCode": 104, "userInitiated": false },
  "recovery": { "sameServerAttempts": 2, "alternativeServerAttempts": 1, "recovered": true, "originalServerId": 45, "newServerId": 51, "durationMs": 20000 },
  "attempts": [
    { "serverId": 45, "stage": "TCP", "result": "Failed", "reason": "TcpTimeout", "durationMs": 5000 },
    { "attemptId": "f88ea39b-cad8-494d-88b1-f258d7ae5e3b", "serverId": 51, "stage": "Tunnel", "result": "Succeeded", "durationMs": 2100 } ],
  "timeline": [
    { "offsetMs": 0, "eventType": "ConnectionLost", "stage": "WebSocket", "reason": "ConnectionReset", "serverId": 45 },
    { "offsetMs": 1000, "eventType": "ReconnectStarted", "serverId": 45 },
    { "offsetMs": 15000, "eventType": "FailoverStarted", "serverId": 51 },
    { "offsetMs": 20000, "eventType": "FailoverSucceeded", "serverId": 51 } ]
}
```

### 9. All attempted servers failed

```json
{
  "schemaVersion": 1, "reportId": "11111111-0009-4000-8000-000000000009",
  "connectionSessionId": "7a1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c01", "sequenceNumber": 14,
  "installationId": "9b1c5f0e-5a47-4c2a-9c77-0f1d2e3a4b5c",
  "occurredAtUtc": "2026-12-27T11:00:00Z", "eventType": "AllServersFailed", "severity": "Error",
  "client": { "platform": "Windows", "version": "1.0.9", "osVersion": "10.0.19045", "architecture": "x64" },
  "network": { "type": "Ethernet", "internetAvailable": true, "backendAvailable": true },
  "connection": { "protocol": "OpenVPN", "transport": "WSS", "selectionMode": "Automatic" },
  "failure": { "stage": "Recovery", "reason": "AllServersFailed", "userInitiated": false },
  "recovery": { "sameServerAttempts": 2, "alternativeServerAttempts": 3, "recovered": false, "originalServerId": 45, "durationMs": 58000 },
  "attempts": [
    { "serverId": 45, "stage": "TCP", "result": "Failed", "reason": "TcpTimeout", "durationMs": 5000 },
    { "serverId": 51, "stage": "TLS", "result": "Failed", "reason": "TlsHandshakeFailed", "durationMs": 5000 },
    { "serverId": 52, "stage": "TCP", "result": "Failed", "reason": "ConnectionRefused", "durationMs": 300 },
    { "serverId": 60, "stage": "VPNHandshake", "result": "Failed", "reason": "VpnHandshakeTimeout", "durationMs": 15000 } ]
}
```

### 10. No eligible servers

```json
{
  "schemaVersion": 1, "reportId": "11111111-0010-4000-8000-000000000010",
  "connectionSessionId": "7a1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c02", "sequenceNumber": 2,
  "occurredAtUtc": "2026-12-27T11:05:00Z", "eventType": "NoEligibleServers", "severity": "Warning",
  "client": { "platform": "iOS", "version": "1.0.4", "osVersion": "19.2" },
  "network": { "type": "WiFi", "internetAvailable": true, "backendAvailable": true },
  "failure": { "stage": "ServerSelection", "reason": "NoEligibleServers", "userInitiated": false }
}
```

### 11. Configuration download failure

```json
{
  "schemaVersion": 1, "reportId": "11111111-0011-4000-8000-000000000011",
  "connectionSessionId": "7a1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c03", "sequenceNumber": 3,
  "occurredAtUtc": "2026-12-27T11:10:00Z", "eventType": "ConfigurationFailed", "severity": "Error",
  "client": { "platform": "macOS", "version": "1.0.6", "osVersion": "26.1", "architecture": "arm64" },
  "network": { "type": "WiFi", "internetAvailable": true, "backendAvailable": true },
  "connection": { "serverId": 45, "protocol": "OpenVPN", "selectionMode": "Manual" },
  "failure": { "stage": "ConfigurationDownload", "reason": "ConfigurationDownloadFailed", "nativeErrorCode": 503, "userInitiated": false }
}
```

(`nativeErrorCode` here carries the HTTP status. Never include the response body.)

### 12. Authentication failure (before login, anonymous)

```json
{
  "schemaVersion": 1, "reportId": "11111111-0012-4000-8000-000000000012",
  "installationId": "9b1c5f0e-5a47-4c2a-9c77-0f1d2e3a4b5c",
  "occurredAtUtc": "2026-12-27T11:15:00Z", "eventType": "AuthenticationFailed", "severity": "Warning",
  "client": { "platform": "Linux", "version": "1.0.2", "architecture": "x86_64" },
  "network": { "type": "Ethernet", "internetAvailable": true, "backendAvailable": true },
  "failure": { "stage": "Authentication", "reason": "AuthenticationFailed", "nativeErrorCode": 401, "userInitiated": false }
}
```

### 13. Subscription / quota rejection

```json
{
  "schemaVersion": 1, "reportId": "11111111-0013-4000-8000-000000000013",
  "connectionSessionId": "7a1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c04", "sequenceNumber": 2,
  "occurredAtUtc": "2026-12-27T11:20:00Z", "eventType": "QuotaExceeded", "severity": "Info",
  "client": { "platform": "Android", "version": "1.0.13" },
  "connection": { "serverId": 45, "protocol": "OpenVPN", "selectionMode": "Automatic" },
  "failure": { "stage": "Backend", "reason": "QuotaExceeded", "userInitiated": false }
}
```

(Use `SubscriptionRequired` / `AccessRevoked` the same way. These are counted as access-policy outcomes, not transport failures.)

### 14. VPN engine termination

```json
{
  "schemaVersion": 1, "reportId": "11111111-0014-4000-8000-000000000014",
  "connectionSessionId": "7a1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c05", "sequenceNumber": 6,
  "occurredAtUtc": "2026-12-27T11:25:00Z", "eventType": "EngineExited", "severity": "Error",
  "client": { "platform": "Windows", "version": "1.0.9", "osVersion": "10.0.22631", "architecture": "x64", "engineVersion": "3.12" },
  "network": { "type": "WiFi", "internetAvailable": true, "backendAvailable": true },
  "connection": { "serverId": 45, "protocol": "OpenVPN", "transport": "UDP", "connectedDurationMs": 90000 },
  "failure": { "stage": "Engine", "reason": "EngineExited", "nativeErrorCode": -1, "userInitiated": false }
}
```

### 15. User cancellation

```json
{
  "schemaVersion": 1, "reportId": "11111111-0015-4000-8000-000000000015",
  "connectionSessionId": "7a1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c06", "sequenceNumber": 3,
  "occurredAtUtc": "2026-12-27T11:30:00Z", "eventType": "UserCancelled", "severity": "Info",
  "client": { "platform": "iOS", "version": "1.0.4" },
  "connection": { "serverId": 45, "protocol": "OpenVPN", "transport": "WSS", "selectionMode": "Automatic" },
  "failure": { "stage": "Application", "reason": "UserCancelled", "userInitiated": true }
}
```

### 16. Delayed offline batch upload

Three events recorded while offline two days ago, uploaded together. `occurredAtUtc` is the device time of each event (server time is stored separately);
`sequenceNumber` restores order even if the batch is shuffled.

```json
{
  "schemaVersion": 1,
  "reports": [
    { "schemaVersion": 1, "reportId": "11111111-0016-4000-8000-000000000161", "connectionSessionId": "0a0b0c0d-1111-4222-8333-444455556666", "sequenceNumber": 1,
      "occurredAtUtc": "2026-12-25T08:00:00Z", "eventType": "ConnectionRequested",
      "client": { "platform": "Android", "version": "1.0.13" }, "network": { "type": "Cellular", "internetAvailable": false, "backendAvailable": false } },
    { "schemaVersion": 1, "reportId": "11111111-0016-4000-8000-000000000162", "connectionSessionId": "0a0b0c0d-1111-4222-8333-444455556666", "sequenceNumber": 2,
      "occurredAtUtc": "2026-12-25T08:00:08Z", "eventType": "ServerSelectionFailed", "severity": "Error",
      "client": { "platform": "Android", "version": "1.0.13" }, "network": { "type": "Cellular", "internetAvailable": false, "backendAvailable": false },
      "failure": { "stage": "ServerSelection", "reason": "ServerListUnavailable", "userInitiated": false } },
    { "schemaVersion": 1, "reportId": "11111111-0016-4000-8000-000000000163", "connectionSessionId": "0a0b0c0d-1111-4222-8333-444455556666", "sequenceNumber": 3,
      "occurredAtUtc": "2026-12-25T08:00:09Z", "eventType": "UserCancelled",
      "client": { "platform": "Android", "version": "1.0.13" }, "failure": { "stage": "Application", "reason": "UserCancelled", "userInitiated": true } }
  ]
}
```

## 9. Admin analytics notes (for dashboards)

* A *session* belongs to the range that contains its **first** report; its outcome is judged on all of its reports (also those after `to`), so consecutive ranges never count a session twice.
* New additive summary fields separate: `unexpectedDisconnectEvents` (events), `unexpectedDisconnections` (sessions with at least one), `reconnectEvents`, `sessionsRecovered`, `sessionsWithPolicyEvent`, `sessionsEstablishedAfterFailure`.
* Server stats: totals (`distinctAsns`, `failuresWithAsn`, `failuresWithCountry`, `topFailureAsnShare`…) are computed over **all** data; only the output lists (`topFailureAsns`, `topFailureCountries`) are limited to 10. The server list is limited to the 25 busiest servers.
* `availability` separates `historicalEvidence` (what was recorded **during** the range; `source` = `SnapshotHistory` | `CurrentFallback` | `None`, `coverage` 0..1) from `currentHealth` (state now, with `probeAgeSeconds`/`probeIsStale`). `serverReportsOnline`/`rfProbeReportsAvailable` are `null` (unknown) when there is no reliable history. Provider-restriction classification is off unless `Availability.ProviderRestrictionEnabled`.
* Telemetry only covers clients that have diagnostics enabled and could upload; it does not represent all users (`coverage` says so, and sampled successes can bias the success rate).

## 10. Compatibility with older backends

An older backend answers `404` to all three routes. Treat it as "diagnostics unavailable": do not queue reports for an endpoint that returned 404
(or drop the queue), and keep legacy behaviour. A newer backend never requires the client to send anything new; the existing crash endpoints
(`POST /api/v1/mobile/crash-ingest`, `POST /api/v1/windows/crash-ingest`) are unchanged and independent.
