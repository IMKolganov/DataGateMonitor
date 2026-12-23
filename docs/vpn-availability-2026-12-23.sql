-- December 2026 production snapshot. All times UTC. Run from repository root:
-- docker exec -i datagate-prod-20261223 psql -X -U postgres -d datagate_db_prod \
--   -P pager=off < docs/vpn-availability-2026-12-23.sql
-- No raw client addresses, identifiers, domains or credentials in the results.
\set ON_ERROR_STOP on
BEGIN TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY;
SET LOCAL search_path = xgb_dashopnvpn, public;
SET LOCAL TIME ZONE 'UTC';
SET LOCAL statement_timeout = '90s';
SET LOCAL lock_timeout = '2s';

\echo '1. Snapshot and server state'
SELECT max("MeasuredAt") AS snap FROM "VpnServerClientTraffics" \gset
SELECT :'snap'::timestamptz AS last_sample, count(*) AS samples,
       count(DISTINCT tableoid) AS tables_with_samples FROM "VpnServerClientTraffics";
SELECT "Key", "BoolValue", "IntValue" FROM "Settings"
WHERE "Key" IN ('AvailabilityCheck_Enabled', 'AvailabilityCheck_IntervalSeconds');
SELECT s."Id", s."ServerName", s."IsOnline", s."IsAvailabilityCheckEnabled" AS probe,
       s."IsAvailableByExternalProbe" AS ok, s."ExternalProbeCheckedAtUtc" AS checked,
       s."ExternalProbeSummary", s."XrayClientsPollError" IS NOT NULL AS poll_error,
       s."IsPiHoleEnabled", s."CreateDate" AS created
FROM "VpnServers" s WHERE NOT s."IsDeleted" AND NOT s."IsDisable" ORDER BY 1;
SELECT count(*) AS active, count(*) FILTER (WHERE s."IsOnline") AS online,
       count(DISTINCT d."PublicIp") FILTER (WHERE s."IsAvailabilityCheckEnabled") AS probed_ips,
       count(*) FILTER (WHERE s."IsAvailabilityCheckEnabled" AND s."IsAvailableByExternalProbe") AS ok
FROM "VpnServers" s LEFT JOIN "VpnServerDiscoveries" d ON d."ResolvedVpnServerId"=s."Id"
WHERE NOT s."IsDeleted" AND NOT s."IsDisable";
SELECT s."IsDeleted", count(*) AS live_flags,
       count(*) FILTER (WHERE c."CommonName" ILIKE 'statusgate%') AS service,
       count(c."UserId") AS with_user, count(DISTINCT c."UserId") AS users,
       count(DISTINCT c."UserId") FILTER (WHERE c."Country"='RU') AS ru_users
FROM "VpnServerClients" c JOIN "VpnServers" s ON c."VpnServerId"=s."Id"
WHERE c."IsConnected" AND NOT s."IsDisable" GROUP BY 1;
SELECT count(DISTINCT "UserId") AS users_with_samples_24h FROM "VpnServerClientTraffics"
WHERE "MeasuredAt" >= :'snap'::timestamptz - interval '24 hours';

\echo '2. Plan assignments at snapshot time, before individual overrides'
WITH assigned AS (
    SELECT "QuotaPlanId", count(DISTINCT "UserId") AS users FROM "UserQuotaPlans"
    WHERE "EffectiveFrom" <= :'snap' AND ("EffectiveTo" IS NULL OR "EffectiveTo" > :'snap')
    GROUP BY 1
)
SELECT q."Name", coalesce(a.users,0) AS users, count(s."Id") AS endpoints,
       string_agg(s."Id"::text, ', ' ORDER BY s."Id") AS server_ids,
       count(DISTINCT set_masklen(d."PublicIp"::inet,24)::cidr)
           FILTER (WHERE family(d."PublicIp"::inet)=4) AS known_ipv4_networks_24
FROM "QuotaPlans" q LEFT JOIN assigned a ON a."QuotaPlanId"=q."Id"
LEFT JOIN "QuotaPlanAllowedServers" l ON l."QuotaPlanId"=q."Id"
LEFT JOIN "VpnServers" s ON s."Id"=l."VpnServerId" AND NOT s."IsDeleted" AND NOT s."IsDisable"
LEFT JOIN "VpnServerDiscoveries" d ON d."ResolvedVpnServerId"=s."Id"
GROUP BY q."Id", q."Name", a.users ORDER BY q."Id";
SELECT "VpnServerId", "Mode", count(*) AS overrides FROM "UserVpnServerAccessRules" GROUP BY 1,2;
SELECT s."Id", network(set_masklen(d."PublicIp"::inet,24)) AS ipv4_24,
       count(DISTINCT c."UserId") AS users, count(DISTINCT c."UserId") FILTER (WHERE c."IsConnected") AS live
FROM "VpnServers" s JOIN "VpnServerDiscoveries" d ON d."ResolvedVpnServerId"=s."Id"
LEFT JOIN "VpnServerClients" c ON c."VpnServerId"=s."Id"
WHERE s."Id" IN (315,317,318) GROUP BY 1,2 ORDER BY 1;

\echo '3. Match notifications by full URL and lifetime. Keep only the last unresolved state for each deleted endpoint.'
WITH events AS (
    SELECT "Id" AS nid, "CreateDate" AS ts, "Type"='availability.check.unreachable' AS down,
           lower(rtrim(substring("Message" FROM '\((https?://[^)]+)\)'),'/')) AS url,
           CASE WHEN "Message" ILIKE '%handshake%' THEN 'TLS'
                WHEN "Message" ILIKE '%name%' THEN 'DNS'
                WHEN "Message" ILIKE '%timed out%' THEN 'timeout' ELSE 'other' END AS reason
    FROM "Notifications" WHERE "Type" LIKE 'availability.check.%' AND "CreateDate" >= '2026-12-01'
), deleted AS (
    SELECT "ServerId" AS sid, min("CreateDate") AS removed FROM "Notifications"
    WHERE "Type"='server.deleted' GROUP BY 1
), matched AS (
    SELECT e.*, s."Id" AS sid, s."CreateDate" AS born, s."IsDeleted" AS gone,
           s."IsAvailableByExternalProbe" AS ok, s."ExternalProbeCheckedAtUtc" AS checked,
           d."PublicIp" AS ip, x.removed,
           CASE WHEN s."ServerType"=1 THEN 'Xray' WHEN e.url LIKE 'https://s1-%' THEN 'UDP'
                WHEN e.url LIKE 'https://s2-%' THEN 'TCP' ELSE 'OpenVPN' END AS stack,
           lead(e.down) OVER w AS next_down, lead(e.ts) OVER w AS next_ts
    FROM events e JOIN "VpnServers" s ON lower(rtrim(s."ApiUrl",'/'))=e.url AND s."CreateDate"<=e.ts
    LEFT JOIN "VpnServerDiscoveries" d ON d."ResolvedVpnServerId"=s."Id"
    LEFT JOIN deleted x ON x.sid=s."Id"
    WHERE x.removed IS NULL OR e.ts<=x.removed
    WINDOW w AS (PARTITION BY s."Id" ORDER BY e.ts,e.nid)
), last_failure AS (
    SELECT *, EXISTS (
        SELECT 1 FROM "VpnServerClients" c WHERE c."VpnServerId"=m.sid
        AND c."CreateDate"<m.ts AND c."UserId" IS NOT NULL
        AND c."CommonName"<>'UNDEF' AND c."CommonName" NOT ILIKE 'statusgate%'
    ) AS used
    FROM matched m WHERE down AND next_ts IS NULL AND gone AND NOT ok AND removed IS NOT NULL
), hosts AS (
    SELECT ip, min(ts) AS lost, max(checked) AS last_check, max(removed) AS removed,
           extract(epoch FROM min(ts)-min(born))/3600 AS hours,
           string_agg(stack,'+' ORDER BY stack) AS stacks, bool_or(used) AS used,
           string_agg(DISTINCT reason,',') AS reason
    FROM last_failure WHERE ip IS NOT NULL GROUP BY ip
), totals AS (
    SELECT (SELECT count(*) FROM events) AS events, count(*) AS matches,
           count(DISTINCT nid) AS unique_matches, count(*) FILTER (WHERE down) AS alerts,
           count(*) FILTER (WHERE NOT down) AS recoveries,
           count(*) FILTER (WHERE down AND NOT next_down) AS paired,
           count(*) FILTER (WHERE down AND NOT next_down AND next_ts-ts <= interval '10 min') AS fast,
           count(*) FILTER (WHERE down AND next_down) AS repeated,
           (SELECT count(*) FROM last_failure) AS removed_after_alert
    FROM matched
)
SELECT t.*, h.* FROM totals t CROSS JOIN (
    SELECT coalesce(stacks, 'All') AS scope, count(*) AS ips,
           count(*) FILTER (WHERE reason='TLS') AS tls, count(*) FILTER (WHERE reason='DNS') AS dns,
           count(*) FILTER (WHERE reason='timeout') AS timeout,
           count(*) FILTER (WHERE last_check-lost>interval '1 hour') AS checked_after_1h,
           count(*) FILTER (WHERE removed-lost<interval '10 min') AS removed_in_10m,
           round((percentile_cont(.5) WITHIN GROUP (ORDER BY hours))::numeric,2) AS median_h,
           count(*) FILTER (WHERE NOT used AND hours<5.0/60) AS unused_first_5m,
           count(*) FILTER (WHERE used) AS used_ips,
           count(*) FILTER (WHERE used AND hours<24) AS used_lt24h,
           count(*) FILTER (WHERE used AND hours<48) AS used_lt48h,
           round((percentile_cont(.5) WITHIN GROUP (ORDER BY hours) FILTER (WHERE used))::numeric,2) AS used_median_h
    FROM hosts GROUP BY GROUPING SETS ((stacks),())
) h ORDER BY h.ips DESC;

\echo '4. Recent timeline and manager status'
SELECT s."Id", split_part(split_part(s."ApiUrl",'/',3),'.',1) AS node, d."PublicIp" AS server_ip,
       s."CreateDate" AS born, s."ExternalProbeCheckedAtUtc" AS last_check,
       s."IsAvailableByExternalProbe" AS ok, x.removed,
       (SELECT max("UpSince") FROM "VpnServerStatusLogs" WHERE "VpnServerId"=s."Id" AND s."ServerType"=0) AS ovpn_up_since,
       (SELECT max("LastUpdate") FROM "VpnServerStatusLogs" WHERE "VpnServerId"=s."Id") AS last_status
FROM "VpnServers" s JOIN "VpnServerDiscoveries" d ON d."ResolvedVpnServerId"=s."Id"
LEFT JOIN LATERAL (SELECT min("CreateDate") AS removed FROM "Notifications"
                   WHERE "Type"='server.deleted' AND "ServerId"=s."Id") x ON true
WHERE coalesce(x.removed,'infinity') >= '2026-12-21' AND (s."Id">=292 OR x.removed IS NOT NULL)
ORDER BY 1;
SELECT "Id", "XrayClientsPollError" FROM "VpnServers" WHERE "Id"=316;
SELECT "CreateDate", split_part("Type",'.',3) AS event,
       split_part(split_part("Message",'//',2),'.',1) AS node,
       split_part("Message",'). ',2) AS result
FROM "Notifications" WHERE "Type" LIKE 'availability.check.%' AND "CreateDate">='2026-12-21' ORDER BY 1;

\echo '5. OpenVPN session starts and increments strictly after each alert, plus Xray profile overlap'
WITH madrid AS (
    SELECT s."Id" AS sid, s."ServerType"=1 AS xr, split_part(split_part(s."ApiUrl",'-',2),'.',1) AS node,
           max(n."CreateDate") FILTER (WHERE n."Type"='availability.check.unreachable') AS ts,
           min(n."CreateDate") FILTER (WHERE n."Type"='server.deleted') AS removed
    FROM "VpnServers" s JOIN "Notifications" n ON
        (n."Type"='availability.check.unreachable' AND position('('||s."ApiUrl"||')' IN n."Message")>0)
        OR (n."Type"='server.deleted' AND n."ServerId"=s."Id")
    WHERE s."Id" IN (292,293,294,307,308,309,310,311,312) GROUP BY 1,2,3
), clients AS (
    SELECT m.*, c."Country" AS country, c."SessionId" AS sess, c."ConnectedSince" AS started,
           c."CommonName" AS profile, c."UserId" AS uid FROM madrid m JOIN "VpnServerClients" c
    ON c."VpnServerId"=m.sid WHERE c."UserId" IS NOT NULL AND c."CommonName"<>'UNDEF'
    AND c."CommonName" NOT ILIKE 'statusgate%'
), starts AS (
    SELECT node, xr, count(*) FILTER (WHERE started>=ts-interval '6 hours' AND started<ts) AS pre6,
           count(*) FILTER (WHERE started>=ts AND started<ts+interval '6 hours') AS post6,
           count(*) FILTER (WHERE started>=ts AND started<removed) AS post_all
    FROM clients GROUP BY 1,2
), samples AS (
    SELECT c.*, t."MeasuredAt" AS mt, t."BytesSent"+t."BytesReceived" AS counter
    FROM clients c JOIN "VpnServerClientTraffics" t ON t."VpnServerId"=c.sid AND t."SessionId"=c.sess
    WHERE t."MeasuredAt">='2026-12-21' AND t."MeasuredAt"<c.removed
), post AS (
    SELECT *, counter-lag(counter) OVER (PARTITION BY sid,sess ORDER BY mt) AS delta
    FROM samples WHERE mt>=ts
), traffic AS (
    SELECT node,xr, count(DISTINCT uid) FILTER (WHERE delta>0) AS users_growing,
           count(DISTINCT (sid,sess)) FILTER (WHERE delta>0 AND started<ts) AS old_sessions,
           count(*) FILTER (WHERE delta<0) AS resets,
           round(sum(delta) FILTER (WHERE delta>0 AND started<ts)/1e6,2) AS old_mb,
           round(sum(delta) FILTER (WHERE delta>0)/1e6,2) AS all_mb,
           round(sum(delta) FILTER (WHERE delta>0 AND country='RU')/1e6,2) AS ru_mb
    FROM post GROUP BY 1,2
), first_sample AS (
    SELECT node,xr,sid,profile, min(mt)>=min(ts) AS new_profile FROM samples GROUP BY 1,2,3,4
)
SELECT s.node,s.xr, CASE WHEN NOT s.xr THEN pre6 END AS ovpn_before_6h,
       CASE WHEN NOT s.xr THEN post6 END AS ovpn_after_6h, CASE WHEN NOT s.xr THEN post_all END AS ovpn_until_deleted,
       t.users_growing, CASE WHEN NOT s.xr THEN old_sessions END AS ovpn_old, resets,
       CASE WHEN NOT s.xr THEN old_mb END AS ovpn_old_mb, CASE WHEN NOT s.xr THEN all_mb END AS ovpn_all_mb,
       CASE WHEN NOT s.xr THEN ru_mb END AS ovpn_ru_mb,
       (SELECT count(*) FROM first_sample f WHERE f.node=s.node AND f.xr=s.xr AND new_profile) AS first_seen_after
FROM starts s JOIN traffic t USING(node,xr) ORDER BY 1,2;

\echo '6. Same clock window for Madrid and controls on 23 December'
SELECT CASE WHEN "VpnServerId" BETWEEN 307 AND 312 THEN 'Madrid' ELSE 'Other' END AS region,
       count(*) FILTER (WHERE "ConnectedSince"<'2026-12-23 07:54:20') AS pre6,
       count(*) FILTER (WHERE "ConnectedSince">='2026-12-23 07:54:20') AS post6,
       count(*) FILTER (WHERE "ConnectedSince">='2026-12-23 07:54:20' AND "Country"='RU') AS post6_ru
FROM "VpnServerClients" WHERE "VpnServerId" IN (299,300,302,303,305,306,308,309,311,312)
AND "UserId" IS NOT NULL AND "CommonName"<>'UNDEF' AND "CommonName" NOT ILIKE 'statusgate%'
AND "ConnectedSince">='2026-12-23 01:54:20' AND "ConnectedSince"<'2026-12-23 13:54:20' GROUP BY 1;

-- A changing Xray lastSeen can change SessionId. Detect activity on a profile
-- within each time window, without adding cumulative counters across sessions.
WITH xray AS (
    SELECT t."VpnServerId" AS sid, c."CommonName" AS profile, t."UserId" AS uid,
           t."MeasuredAt" AS mt, t."MeasuredAt">='2026-12-23 07:54:20' AS post,
           t."BytesReceived"+t."BytesSent" AS counter
    FROM "VpnServerClientTraffics" t JOIN "VpnServerClients" c
    ON t."VpnServerId"=c."VpnServerId" AND t."SessionId"=c."SessionId"
    WHERE t."VpnServerId" IN (297,298,301,304,307,310,313,314,315) AND t."UserId" IS NOT NULL
      AND t."MeasuredAt">='2026-12-23 01:54:20' AND t."MeasuredAt"<'2026-12-23 13:54:20'
), changes AS (
    SELECT *, counter>lag(counter) OVER (PARTITION BY sid,profile,post ORDER BY mt) AS growing FROM xray
)
SELECT CASE WHEN sid IN (307,310) THEN 'Madrid' ELSE 'Other' END AS region, post,
       count(DISTINCT uid) FILTER (WHERE growing) AS users_with_growth,
       max(mt) FILTER (WHERE growing) AS last_growth
FROM changes GROUP BY 1,2 ORDER BY 1,2;

\echo '7. Users sampled in Madrid before both alerts and on other nodes after both'
WITH cohort AS (
    SELECT DISTINCT "UserId" AS uid FROM "VpnServerClientTraffics"
    WHERE "VpnServerId" BETWEEN 307 AND 312 AND "UserId" IS NOT NULL
      AND "MeasuredAt">='2026-12-23 02:00' AND "MeasuredAt"<'2026-12-23 07:30'
)
SELECT q."QuotaPlanId", count(DISTINCT uid) AS users,
       count(DISTINCT uid) FILTER (WHERE t."VpnServerId" NOT BETWEEN 307 AND 312 AND t."MeasuredAt"<'2026-12-23 14:00') AS other_6h,
       count(DISTINCT uid) FILTER (WHERE t."VpnServerId"=315 AND t."MeasuredAt"<'2026-12-23 14:00') AS frankfurt_6h,
       count(DISTINCT uid) FILTER (WHERE t."VpnServerId" NOT BETWEEN 307 AND 312) AS other_by_snapshot,
       count(DISTINCT uid) FILTER (WHERE t."VpnServerId" IN (317,318)) AS new_madrid
FROM cohort c JOIN "UserQuotaPlans" q ON c.uid=q."UserId" AND q."EffectiveFrom"<=:'snap'
    AND (q."EffectiveTo" IS NULL OR q."EffectiveTo">:'snap')
LEFT JOIN "VpnServerClientTraffics" t ON c.uid=t."UserId" AND t."MeasuredAt">='2026-12-23 08:00'
GROUP BY GROUPING SETS ((q."QuotaPlanId"),());

\echo '8. Log freshness, independent OpenVPN sessions and daily rollup'
SELECT max("QueriedAtUtc") AS last_query, max("CreateDate") AS last_insert, max("VpnServerId") AS max_id
FROM "VpnDnsQueryLogs";
SELECT max("CreateDate") AS last_event, max("VpnServerId") AS max_id FROM "VpnServerEventLogs";
SELECT count(*) AS user_sessions, count(DISTINCT c."UserId") AS users
FROM "VpnServerClients" c JOIN "VpnServers" s ON c."VpnServerId"=s."Id"
WHERE s."ServerType"=0 AND c."ConnectedSince">='2026-12-21 09:55' AND c."UserId" IS NOT NULL
AND c."CommonName"<>'UNDEF' AND c."CommonName" NOT ILIKE 'statusgate%';
SELECT "Type", count(*) FROM "Notifications"
WHERE "Type" LIKE 'pihole.collector.%' AND "CreateDate">='2026-12-21 09:55' GROUP BY 1;
SELECT "CreateDate", "Type", "Message" FROM "Notifications"
WHERE "Type" LIKE 'traffic.daily-rollup.%' AND "CreateDate">='2026-12-23' ORDER BY 1;
SELECT "DayUtc", count(*) AS rows, count(DISTINCT "UserId") AS users,
       round(sum("TrafficInBytes"+"TrafficOutBytes")/1e9,1) AS recorded_gb
FROM "VpnServerClientTrafficDailies" WHERE "DayUtc">='2026-12-20' GROUP BY 1 ORDER BY 1;
COMMIT;
