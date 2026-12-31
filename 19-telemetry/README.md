# Chapter 19: Telemetry

[OpenTelemetry](https://opentelemetry.io/) tracing lets Keycloak emit **distributed traces** for
every request it handles — each login, token exchange, or admin call becomes a tree of spans
(HTTP request, DB queries, cache lookups, transaction commits) that an observability backend can
visualize, search, and alert on. This is the first chapter whose feature is **server-wide, not
realm-scoped**: every other chapter extends the shared base realm, but tracing is turned on with
server start flags and has no realm configuration at all.

This chapter proves tracing works end-to-end: enable it, drive a couple of real logins through
`kc-basics-client`, and confirm the resulting traces are genuinely visible in a trace backend
(Jaeger), not just that the server accepted the flag.

## Version decision

OpenTelemetry tracing (`opentelemetry` feature) shipped **preview** in upstream Keycloak 26.0 and
was promoted to **supported** in 26.1 — well before this project's RHBK 26.6 baseline.

**Confirmed at runtime for this chapter**: RHBK 26.6.10
(`registry.redhat.io/rhbk/keycloak-rhel9:26.6`, the same image this project uses everywhere else)
already has `opentelemetry` in its installed feature set — no community-Keycloak fallback needed,
and no server feature flag required, just `--tracing-enabled=true`:

```
podman-compose -f ../podman-compose.yml -f podman-compose.telemetry.yml up -d
```

The server's own startup log confirms it:

```
INFO  [io.quarkus] (main) Installed features: [agroal, cdi, hibernate-orm, jdbc-h2, keycloak,
narayana-jta, opentelemetry, reactive-routes, rest, rest-jackson, smallrye-context-propagation, vertx]
```

(`podman-compose.telemetry.yml` adds `--tracing-enabled=true --tracing-endpoint=http://jaeger:4317`
to the `command`, plus a Jaeger v2 sink service. `--features=cimd` is carried over unchanged — it's
needed for the base realm export to import at all since Chapter 18, unrelated to telemetry. No
other chapter's realm config is touched.)

## Scope: tracing only

"Telemetry" as a 26.x highlight refers specifically to **OpenTelemetry tracing**. Keycloak also has
a separate, older, already-existing metrics feature (`--metrics-enabled`, Micrometer/Prometheus at
`/metrics`) — that's a different, pre-existing capability and stays out of this chapter's scope.

## Trace sink: Jaeger v2

`podman-compose.telemetry.yml` stands up `jaegertracing/jaeger:2.5.0` as the local viewer — Jaeger
v2 is OTel-Collector-based and speaks OTLP natively (Jaeger v1 is EOL as of December 2025), so no
separate OTel Collector is needed. It exposes OTLP gRPC on `4317` (what `--tracing-endpoint` points
at), OTLP HTTP on `4318`, and its own query API/UI on `16686`.

## Setup

```
podman-compose -f podman-compose.yml -f 19-telemetry/podman-compose.telemetry.yml up -d
cd 19-telemetry
```

The full sequence below is also captured in `./telemetry-demo.sh` if you'd rather run it in one
shot. Otherwise, work through the numbered steps below one at a time.

```bash
export BASE="http://localhost:8080"
export JAEGER="http://localhost:16686"
export REALM="kc-features-demo"
```

## 1. Drive a successful login

A plain password-grant token request through `kc-basics-client` — nothing telemetry-specific about
the call itself, which is the point: tracing is transparent to callers.

```bash
curl -s -X POST "$BASE/realms/$REALM/protocol/openid-connect/token" \
  -d grant_type=password -d client_id=kc-basics-client -d username=bob -d password=bob-password \
  -o /dev/null -w 'HTTP %{http_code}\n'
```

**Actual output:**

```
HTTP 200
```

## 2. Drive a failed login

A wrong password, to confirm failures get traced too, not just successes.

```bash
curl -s -X POST "$BASE/realms/$REALM/protocol/openid-connect/token" \
  -d grant_type=password -d client_id=kc-basics-client -d username=bob -d password=wrong-password \
  -o /dev/null -w 'HTTP %{http_code}\n'
```

**Actual output:**

```
HTTP 400
```

## 3. Confirm Jaeger registered the `keycloak` service

```bash
curl -s "$JAEGER/api/services" | jq
```

**Actual output:**

```json
{
  "data": ["keycloak"],
  "total": 1,
  "limit": 0,
  "offset": 0,
  "errors": null
}
```

A service only shows up here once it has actually exported a span — this alone confirms the OTLP
pipeline (Keycloak → `jaeger:4317`) is working, before even looking at individual traces.

## 4. Find the two token-request traces and their real outcomes

Each HTTP request Keycloak handles becomes one root span (`POST
/realms/{realm}/protocol/{protocol}/token` here) with the real HTTP status attached as a tag, plus
every DB query / transaction commit it triggered underneath as child spans.

```bash
curl -s "$JAEGER/api/traces?service=keycloak&limit=20" | jq '
  .data[]
  | select(.spans[] | .operationName == "POST /realms/{realm}/protocol/{protocol}/token")
  | {
      traceID,
      spanCount: (.spans | length),
      status: (.spans[] | select(.operationName == "POST /realms/{realm}/protocol/{protocol}/token") | .tags[] | select(.key == "http.response.status_code") | .value)
    }
'
```

**Actual output:**

```json
{
  "traceID": "fe31397713662354606b6eb20b163e6e",
  "spanCount": 71,
  "status": 200
}
{
  "traceID": "a076fb36ad1083e5b5c74b0fcb613734",
  "spanCount": 23,
  "status": 400
}
```

Two distinct traces, each carrying the real outcome of its request (`200` for the successful login,
`400` for the rejected one) as a span tag — proving tracing captures genuine request outcomes, not
just "a request happened." The successful login's trace has far more spans (71 vs. 23): a full
password-grant token issuance touches far more of the server (user lookup, credential check, token
minting, session/cache writes) than a credential check that fails early. Open
`http://localhost:16686` in a browser and search for service `keycloak` to see either trace's full
span waterfall.

## Cleanup

```
podman-compose -f podman-compose.yml -f 19-telemetry/podman-compose.telemetry.yml down -v
```

## Key facts and gotchas discovered along the way

- **RHBK 26.6 needs no community-Keycloak fallback and no feature flag for tracing itself** —
  `opentelemetry` is in the installed-features list out of the box; only `--tracing-enabled=true`
  (default `false`) is required to turn it on.
- **This chapter touches zero realm configuration.** Every other chapter in this project extends
  the shared base realm export; tracing is purely a server start-flag concern, so
  `realm-exports/kc-features-demo.json` is unchanged by this chapter.
- **Metrics and tracing are separate features.** `--metrics-enabled` (Micrometer/Prometheus at
  `/metrics`) existed before 26.0 and is unrelated to `--tracing-enabled`; enabling one does not
  enable the other. This chapter only turns on tracing.
- **A newer `--telemetry-*` flag family exists alongside the older `--tracing-*` ones.**
  `--tracing-endpoint` (and `--tracing-sampler-*`) now *inherit* from `--telemetry-endpoint` if not
  set explicitly, and default to `http://localhost:4317` either way — this chapter sets
  `--tracing-endpoint` explicitly to the Jaeger service's compose DNS name (`jaeger`), since
  "localhost" inside the Keycloak container isn't the Jaeger container.
- **Jaeger v2, not v1.** Jaeger v1 reached end-of-life in December 2025; v2
  (`jaegertracing/jaeger`) is built on the OTel Collector and accepts OTLP directly on the same
  ports (4317 gRPC / 4318 HTTP) — no separate collector process needed between Keycloak and Jaeger.
- **Every sampled request becomes a trace, success or failure alike** — confirmed directly (step 4):
  a rejected login (`400`) is just as visible in Jaeger as an accepted one (`200`), each tagged with
  its real `http.response.status_code`. The default sampler (`traceidratio`, ratio `1.0`) samples
  everything, which is why no request was missed here; a production deployment would typically
  lower `--tracing-sampler-ratio` to avoid tracing every single request.

## Specifications implemented

- [OpenTelemetry Tracing Specification](https://opentelemetry.io/docs/specs/otel/trace/) — spans,
  trace context propagation, and the OTLP export protocol, as implemented by Keycloak's built-in
  `opentelemetry` feature.
