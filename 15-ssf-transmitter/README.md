# Chapter 15: SSF Transmitter support

The **OpenID Shared Signals Framework (SSF) 1.0** defines a standard way for one identity system
to push security-relevant signals — a session was revoked, a credential changed, an account was
disabled — to other relying parties in near real time. Signals are encoded as JWS-signed
[Security Event Tokens (SETs), RFC 8417](https://www.rfc-editor.org/rfc/rfc8417): a receiver
verifies each SET against the transmitter's JWKS and acts on it locally, e.g. terminating its own
cached session when Keycloak signals a logout. **CAEP** (Continuous Access Evaluation Profile) and
**RISC** (Risk Incident Sharing and Coordination) are the two event-payload profiles SSF 1.0 names;
Keycloak implements one event type from each: CAEP's `session-revoked`/`credential-change`, and
RISC's `account-disabled`/`account-enabled`/`account-purged`.

Keycloak plays the **Transmitter** role only — it observes user/session/credential events, maps
them to typed SETs, signs them, and delivers them to registered **Receivers**. (Receiver support —
Keycloak *consuming* signals from someone else's transmitter — is a separate, not-yet-implemented
feature; see upstream issue #43614.)

## Version and feature-flag decision

SSF Transmitter support landed as an **experimental** feature (`Profile.Feature.SSF`, flag `ssf`)
in upstream Keycloak **26.7.0**. It is not in RHBK 26.6 at all, and it's still experimental even in
upstream 26.8. This chapter therefore uses **community Keycloak 26.8.2** with the feature
explicitly enabled, the same fallback pattern Chapters 02 (SAML step-up) and 05 (federated client
authentication) used:

```
podman-compose -f ../podman-compose.yml -f podman-compose.ssf.yml up -d
```

(`podman-compose.ssf.yml` overrides the image to `quay.io/keycloak/keycloak:26.8.2` and the command
to `start-dev --import-realm --features=ssf`.) Confirmed at runtime: the server log on startup logs
`WARN [org.keycloak.common.Profile] Experimental features enabled: ssf:v1`, and the RHBK 26.6 image
has no such feature at all (`--features=ssf` is simply not a recognized value on that build).

## Push vs. poll delivery: this chapter uses **POLL** (RFC 8936)

Keycloak's SSF Transmitter supports both delivery mechanisms per stream:

- **PUSH (RFC 8935)**: Keycloak makes an outbound `POST` to a receiver-supplied URL whenever a SET
  is ready. The receiver-supplied URL must pass the `ssf.validPushUrls` allow-list on the receiver
  client *and* — after that match — must use the `https` scheme and **must not resolve to a
  loopback/link-local/site-local/unique-local/multicast address**. That second check is a
  hard-coded SSRF defense with no realm-level opt-out short of the `allow-insecure-push-targets`
  SPI flag (off by default, and the docs explicitly say it's "never auto-enabled in `start-dev`" —
  the exact mode this repo's stack runs in). A local single-container demo has no public HTTPS
  endpoint to push to, so PUSH is not practical here without reaching for a flag the docs
  discourage.
- **POLL (RFC 8936)**: Keycloak hosts the endpoint itself
  (`POST /realms/{realm}/ssf/transmitter/receivers/{clientId}/streams/{streamId}/poll`) and the
  receiver fetches events on its own cadence, authenticating with the same bearer token it uses for
  the SSF management API. No inbound connectivity to the receiver is needed at all.

**This chapter uses POLL.** It needs no second HTTP listener, no TLS, and no public hostname — the
receiver stand-in is just `curl`/a short script calling Keycloak's own poll endpoint, which matches
this repo's "no shared demo app" scope. Note from the docs: HTTP long-polling
(`returnImmediately=false`, `maxWait`) is parsed but **not honored** — every poll call returns
immediately with whatever is currently queued, confirmed below (an empty-queue poll returns
`{"sets":{},"moreAvailable":false}` with no delay).

## What's in the realm

**`realm-exports/kc-features-demo.json`:**
- **Realm attribute `ssf.transmitterEnabled: "true"`** — the literal switch that turns on this
  realm's SSF endpoints. Without it the discovery document and every `/ssf/...` path return `404`
  even though the server-wide `ssf` feature flag is on (confirmed: this is a *realm*-level opt-in
  layered on top of the *server*-level feature flag).
- **`kc-ssf-receiver`**: a new confidential, service-account-only client standing in for an
  external SSF Receiver, with `ssf.enabled: "true"` (the attribute that makes a client eligible as
  an SSF receiver at all) and `ssf.requireServiceAccount: "true"`.

**Not in the export, assigned live instead** (see Setup step 0, and why below): the `ssf.read` and
`ssf.manage` optional client scopes on `kc-ssf-receiver`. These two scopes are **not realm-config
objects you can declare up front** — Keycloak's SSF realm-post-create listener creates them in the
realm automatically, *after* it processes `ssf.transmitterEnabled` during import. A realm export
can't reference a client-scope object that doesn't exist yet at parse time, and there's no "assign
this scope by name once it shows up" declaration in the realm JSON schema, so the only way to wire
them onto the receiver client is a one-time live admin REST call after the realm has already
imported. (This mirrors what Keycloak's own SSF poll-delivery integration test does — see
`SsfTransmitterPollDeliveryTests.assignOptionalClientScopes`, which does exactly this over the
admin client rather than via realm config.) Without these scopes, a client-credentials token for
`kc-ssf-receiver` can't call any `/ssf/transmitter/...` endpoint — Keycloak rejects it the same way
it would reject a token missing any other required scope.

## Setup

```
podman-compose -f podman-compose.yml -f 15-ssf-transmitter/podman-compose.ssf.yml up -d
cd 15-ssf-transmitter
```

The full sequence below is also captured in `./ssf-transmitter-demo.sh` if you'd rather run it in
one shot. Otherwise, work through the numbered steps below one at a time — each is a small,
self-contained `curl`/`node` snippet you can paste straight into your terminal, and it carries
forward the shell variables (`$BASE`, `$STREAM_ID`, ...) the next step needs.

```bash
export BASE=http://localhost:8080/realms/kc-features-demo
export ADMIN_BASE=http://localhost:8080/admin/realms/kc-features-demo
export TOKEN_URL="$BASE/protocol/openid-connect/token"
export RECEIVER_CLIENT=kc-ssf-receiver
export RECEIVER_SECRET=kc-ssf-receiver-secret

# small helper used throughout: pull one or more keys out of a JSON blob on stdin
json() { python3 -I -c "import json,sys;d=json.load(sys.stdin)
for k in sys.argv[1:]:
    d = d[k] if not k.isdigit() else d[int(k)]
print(d)" "$@"; }

receiver_token() {
  curl -s -X POST "$TOKEN_URL" -u "$RECEIVER_CLIENT:$RECEIVER_SECRET" \
    -d grant_type=client_credentials -d scope="ssf.manage ssf.read" | json access_token
}
```

## 0. One-time setup: assign the `ssf.read`/`ssf.manage` optional scopes to `kc-ssf-receiver`

These two optional client scopes are created by Keycloak's SSF realm-post-create listener, *after*
realm import runs — they can't be declared in the realm export (see "What's in the realm" above),
so a fresh realm needs this one-time admin REST call before `kc-ssf-receiver` can call any
`/ssf/transmitter/...` endpoint.

```bash
ADMIN_TOKEN=$(curl -s -X POST http://localhost:8080/realms/master/protocol/openid-connect/token \
  -d grant_type=password -d client_id=admin-cli -d username=admin -d password=admin | json access_token)
CLIENT_UUID=$(curl -s "$ADMIN_BASE/clients?clientId=$RECEIVER_CLIENT" -H "Authorization: Bearer $ADMIN_TOKEN" | json 0 id)

for scope in ssf.manage ssf.read; do
  SCOPE_ID=$(curl -s "$ADMIN_BASE/client-scopes" -H "Authorization: Bearer $ADMIN_TOKEN" \
    | python3 -I -c "import json,sys;print([s['id'] for s in json.load(sys.stdin) if s['name']=='$scope'][0])")
  curl -s -o /dev/null -w "assign $scope -> HTTP %{http_code}\n" -X PUT \
    "$ADMIN_BASE/clients/$CLIENT_UUID/optional-client-scopes/$SCOPE_ID" -H "Authorization: Bearer $ADMIN_TOKEN"
done
```

**Actual output:**

```
assign ssf.manage -> HTTP 204
assign ssf.read -> HTTP 204
```

## 1. Fetch the SSF discovery document

Standard SSF-flavored discovery — advertises both delivery methods, and the stream/subject/
verification management endpoints this chapter exercises next.

```bash
curl -s "$BASE/.well-known/ssf-configuration" | python3 -I -m json.tool
```

**Actual output:**

```json
{
    "spec_version": "1_0",
    "issuer": "http://localhost:8080/realms/kc-features-demo",
    "jwks_uri": "http://localhost:8080/realms/kc-features-demo/protocol/openid-connect/certs",
    "delivery_methods_supported": [
        "urn:ietf:rfc:8935",
        "urn:ietf:rfc:8936",
        "https://schemas.openid.net/secevent/risc/delivery-method/push",
        "https://schemas.openid.net/secevent/risc/delivery-method/poll"
    ],
    "configuration_endpoint": "http://localhost:8080/realms/kc-features-demo/ssf/transmitter/streams",
    "status_endpoint": "http://localhost:8080/realms/kc-features-demo/ssf/transmitter/streams/status",
    "add_subject_endpoint": "http://localhost:8080/realms/kc-features-demo/ssf/transmitter/subjects/add",
    "remove_subject_endpoint": "http://localhost:8080/realms/kc-features-demo/ssf/transmitter/subjects/remove",
    "verification_endpoint": "http://localhost:8080/realms/kc-features-demo/ssf/transmitter/verify",
    "critical_subject_members": [
        "user"
    ],
    "default_subjects": "NONE",
    "authorization_schemes": [
        {
            "spec_urn": "urn:ietf:rfc:6749"
        }
    ]
}
```

## 2. Register a POLL stream for the `session-revoked` CAEP event

`kc-ssf-receiver` authenticates with its own client-credentials token and asks for a **POLL**
delivery stream (see "Push vs. poll delivery" above for why this chapter avoids PUSH), requesting
only the CAEP `session-revoked` event type even though the transmitter supports five.

```bash
RTOKEN=$(receiver_token)
STREAM=$(curl -s -X POST "$BASE/ssf/transmitter/streams" \
  -H "Authorization: Bearer $RTOKEN" -H "Content-Type: application/json" \
  -d '{"delivery":{"method":"urn:ietf:rfc:8936"},"events_requested":["https://schemas.openid.net/secevent/caep/event-type/session-revoked"],"description":"Chapter 15 demo stream"}')
echo "$STREAM" | python3 -I -m json.tool
export STREAM_ID=$(echo "$STREAM" | json stream_id)
```

**Actual output:**

```json
{
    "stream_id": "7f9513f2-7d70-453a-903f-47e78cfa9809",
    "iss": "http://localhost:8080/realms/kc-features-demo",
    "aud": [
        "kc-ssf-receiver/7f9513f2-7d70-453a-903f-47e78cfa9809"
    ],
    "events_supported": [
        "https://schemas.openid.net/secevent/risc/event-type/account-enabled",
        "https://schemas.openid.net/secevent/risc/event-type/account-disabled",
        "https://schemas.openid.net/secevent/caep/event-type/credential-change",
        "https://schemas.openid.net/secevent/risc/event-type/account-purged",
        "https://schemas.openid.net/secevent/caep/event-type/session-revoked"
    ],
    "events_requested": [
        "https://schemas.openid.net/secevent/caep/event-type/session-revoked"
    ],
    "events_delivered": [
        "https://schemas.openid.net/secevent/caep/event-type/session-revoked"
    ],
    "delivery": {
        "method": "urn:ietf:rfc:8936",
        "endpoint_url": "http://localhost:8080/realms/kc-features-demo/ssf/transmitter/receivers/kc-ssf-receiver/streams/7f9513f2-7d70-453a-903f-47e78cfa9809/poll"
    },
    "min_verification_interval": 60,
    "description": "Chapter 15 demo stream"
}
```

## 3. Log `alice` in and subscribe her as an SSF subject

This realm's `default_subjects` policy is `NONE` — a user produces no signal for any receiver
until explicitly subscribed via `POST /ssf/transmitter/subjects/add`. `alice`'s subject identifier
comes from her `id_token`'s `sub` claim (not the access token — see Gotchas below for why).

```bash
OTP=$(node ../generate-otp.mjs 2>/dev/null | tail -1 | awk '{print $1}')
ALICE_RESP=$(curl -s -X POST "$TOKEN_URL" -d grant_type=password -d client_id=kc-basics-client \
  -d username=alice -d password=alice-password -d totp="$OTP" -d scope=openid)
ALICE_SUB=$(echo "$ALICE_RESP" | python3 -I -c "
import json,sys,base64
t = json.load(sys.stdin)['id_token']
p = t.split('.')[1]
p += '=' * (-len(p) % 4)
print(json.loads(base64.urlsafe_b64decode(p))['sub'])")
export ALICE_REFRESH=$(echo "$ALICE_RESP" | json refresh_token)
echo "alice's sub: $ALICE_SUB"

RTOKEN=$(receiver_token)
curl -s -w "\nsubjects/add -> HTTP %{http_code}\n" -X POST "$BASE/ssf/transmitter/subjects/add" \
  -H "Authorization: Bearer $RTOKEN" -H "Content-Type: application/json" \
  -d '{"stream_id":"'"$STREAM_ID"'","subject":{"format":"iss_sub","iss":"'"$BASE"'","sub":"'"$ALICE_SUB"'"}}'
```

**Actual output:**

```
alice's sub: 37e1914e-3baf-44dd-9b5c-eff68fa88a29
{}
subjects/add -> HTTP 200
```

## 4. Trigger the underlying action: log `alice` out

This is the real event the `session-revoked` CAEP signal reports on — the SET isn't a synthetic
test fixture, it's Keycloak observing an actual logout.

```bash
curl -s -w "logout -> HTTP %{http_code}\n" -o /dev/null -X POST "$BASE/protocol/openid-connect/logout" \
  -d client_id=kc-basics-client -d refresh_token="$ALICE_REFRESH"
```

**Actual output:**

```
logout -> HTTP 204
```

## 5. Poll the stream: the dispatcher should have enqueued a signed SET

```bash
sleep 2
RTOKEN=$(receiver_token)
POLL1=$(curl -s -X POST "$BASE/ssf/transmitter/receivers/$RECEIVER_CLIENT/streams/$STREAM_ID/poll" \
  -H "Authorization: Bearer $RTOKEN" -H "Content-Type: application/json" -d '{"maxEvents":5}')
echo "$POLL1" | python3 -I -m json.tool
export SET_JTI=$(echo "$POLL1" | python3 -I -c "import json,sys;d=json.load(sys.stdin);print(next(iter(d['sets']),''))")
export SET_JWT=$(echo "$POLL1" | python3 -I -c "import json,sys;d=json.load(sys.stdin);print(d['sets'].get('$SET_JTI',''))")
```

**Actual output** (SET truncated for readability — it's one long base64url JWS):

```json
{
    "sets": {
        "6e6f6716-8445-10c1-58bb-ff2bedf3ed4e": "eyJhbGciOiJSUzI1NiIsInR5cCIgOiAic2VjZXZlbnQrand0Iiwia2lkIiA6ICJBQ1JwSDdFT0Y5WVhfTkhteDl5M0lJdkRWZG1uYS1qX1lrNEpZVWprdXVvIn0...(truncated)"
    },
    "moreAvailable": false
}
```

## 6. Decode and cryptographically verify the SET's RS256 signature

`verify-set.mjs` fetches `jwks_uri` (the realm's ordinary OIDC certs endpoint — there's no
separate SSF-only keypair), picks the key matching the SET's `kid`, and verifies the RS256
signature with only Node's built-in `crypto` module (no npm dependencies — same style as Chapter
04's `make-dpop-proof.mjs`).

```bash
node verify-set.mjs "$BASE/protocol/openid-connect/certs" "$SET_JWT"
```

**Actual output:**

```json
header: {
  "alg": "RS256",
  "typ": "secevent+jwt",
  "kid": "ACRpH7EOF9YX_NHmx9y3IIvDVdmna-j_Yk4JYUjkuuo"
}
payload: {
  "jti": "6e6f6716-8445-10c1-58bb-ff2bedf3ed4e",
  "iss": "http://localhost:8080/realms/kc-features-demo",
  "iat": 1798618462,
  "aud": "kc-ssf-receiver/7f9513f2-7d70-453a-903f-47e78cfa9809",
  "events": {
    "https://schemas.openid.net/secevent/caep/event-type/session-revoked": {
      "event_timestamp": 1798618462,
      "initiating_entity": "user",
      "reason_admin": {
        "en": "User logout"
      }
    }
  },
  "sub_id": {
    "format": "complex",
    "user": {
      "format": "iss_sub",
      "iss": "http://localhost:8080/realms/kc-features-demo",
      "sub": "37e1914e-3baf-44dd-9b5c-eff68fa88a29"
    },
    "session": {
      "format": "opaque",
      "id": "J8UwEHiOkJRQ-SM_l1F4AdQP"
    }
  },
  "txn": "1816e36f-1422-4e3e-9d8f-0614a0a9fc9c"
}
signature valid (RS256, kid=ACRpH7EOF9YX_NHmx9y3IIvDVdmna-j_Yk4JYUjkuuo): true
```

## 7. Ack the SET and poll again — the queue should now be empty

```bash
RTOKEN=$(receiver_token)
curl -s -X POST "$BASE/ssf/transmitter/receivers/$RECEIVER_CLIENT/streams/$STREAM_ID/poll" \
  -H "Authorization: Bearer $RTOKEN" -H "Content-Type: application/json" \
  -d '{"maxEvents":5,"ack":["'"$SET_JTI"'"]}' | python3 -I -m json.tool
```

**Actual output:**

```json
{
    "sets": {},
    "moreAvailable": false
}
```

## Cleanup

```
podman-compose -f podman-compose.yml -f 15-ssf-transmitter/podman-compose.ssf.yml down -v
```

## Key facts and gotchas discovered along the way

- **Discovery document, two forms.** The spec-mandated host-rooted form
  (`/.well-known/ssf-configuration/realms/{realm}`) only works when Keycloak is deployed at the web
  root (`KC_HTTP_RELATIVE_PATH` empty). This repo uses the realm-scoped alternative,
  `GET /realms/{realm}/.well-known/ssf-configuration`, which this chapter's script uses throughout.
- **`jwks_uri` is just the normal OIDC certs endpoint** —
  `/realms/{realm}/protocol/openid-connect/certs`. SETs are signed with the realm's regular active
  signing key; there's no separate SSF-only keypair. `verify-set.mjs` fetches this URL directly.
- **The SET's JOSE header `typ` is `secevent+jwt`**, not `JWT` — per RFC 8417 §2.3. Blindly reusing
  a generic JWT-decode helper that assumes `typ: "JWT"` would silently skip this check.
- **Multi-stream per receiver is not supported.** A second `POST /streams` for the same receiver
  client returns `409 Conflict`; `DELETE /streams` removes the one stream a receiver owns.
- **`default_subjects: NONE` means opt-in delivery** — a user produces no signal for any receiver
  until explicitly added via `POST /ssf/transmitter/subjects/add`, confirmed by running the demo
  once *without* that call: polling after a logout returned `{"sets":{}}`. The alternative realm
  policy, `ALL`, would deliver for every user by default.
- **Subject subscriptions outlive the stream.** `subjects/add` is keyed by the receiver *client*
  and user, not by `stream_id` — deleting and recreating a stream for the same receiver client does
  **not** require re-subscribing already-added users. Confirmed by deleting and recreating
  `kc-ssf-receiver`'s stream mid-session and seeing `alice`'s subscription (and her subsequent
  logout's SET) survive the stream's deletion.
- **`kc-basics-client`'s access token has no `sub` claim on this build** (only its `id_token`
  does) — not SSF-specific, but it tripped up the first version of this chapter's script, which
  decoded the access token to find `alice`'s subject identifier and got a `KeyError`. The script
  decodes the `id_token` instead.
- **Every poll call returns immediately** regardless of the `returnImmediately`/`maxWait`
  parameters it accepts — long-polling is parsed but not implemented yet, confirmed by the instant
  (no artificial delay) `{"sets":{},"moreAvailable":false}` response after acking the one queued
  SET.
- **`ssf.read`/`ssf.manage` optional client scopes are realm-post-create artifacts**, not
  declarable realm-export content (see "What's in the realm" above) — this is the one piece of
  this chapter's config that lives outside the realm JSON and must be applied live, every time the
  realm is freshly imported (the demo script's step 0 handles this).
- **PUSH's SSRF guard (loopback/link-local/site-local/unique-local/multicast rejection on the
  final resolved URL) applies after the receiver's `ssf.validPushUrls` allow-list match**, so even
  allow-listing `http://localhost:...` wouldn't help locally — the scheme/host-class check runs
  independently and rejects it regardless. This, combined with PUSH's hard `https`-only requirement
  outside of `allow-insecure-push-targets`, is the full reasoning behind this chapter's POLL choice
  above.

## Specifications implemented

- [OpenID Shared Signals Framework 1.0 (Final)](https://openid.net/specs/openid-sharedsignals-framework-1_0-final.html)
  — stream/subject management, verification, delivery negotiation, metadata.
- [RFC 8417](https://www.rfc-editor.org/rfc/rfc8417) — Security Event Tokens (SETs).
- [RFC 8936](https://www.rfc-editor.org/rfc/rfc8936) — SET delivery via HTTP POLL (used here).
- [RFC 9493](https://www.rfc-editor.org/rfc/rfc9493) — Subject Identifiers (`iss_sub`, `complex`,
  etc. — this chapter's SET uses `complex` with nested `user`/`session` sub-identifiers).
- [CAEP Interoperability Profile 1.0 (draft)](https://openid.net/specs/openid-caep-interoperability-profile-1_0.html)
  — `session-revoked` (used here) and `credential-change`.
