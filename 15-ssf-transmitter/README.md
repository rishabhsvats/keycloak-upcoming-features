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
./ssf-transmitter-demo.sh
```

The script, against the running stack:
0. **One-time setup**: logs in as realm admin and assigns the `ssf.read`/`ssf.manage` optional
   client scopes to `kc-ssf-receiver` (see above — this can't be done at import time).
1. Fetches the SSF discovery document.
2. Gets a client-credentials token for `kc-ssf-receiver` (scope `ssf.manage ssf.read`) and
   registers a **POLL** stream for the CAEP `session-revoked` event type.
3. Logs `alice` in (password + her pre-seeded OTP) and explicitly subscribes her as an SSF
   *subject* via `POST /ssf/transmitter/subjects/add` — required because this realm's
   `default_subjects` policy is `NONE` (opt-in delivery; the alternative, `ALL`, would deliver
   events for every user without an explicit subscription).
4. Logs `alice` out — **the underlying action** the `session-revoked` CAEP event reports on.
5. Polls the stream and shows the signed SET that was enqueued.
6. Decodes the SET and **cryptographically verifies its RS256 signature** against the realm's JWKS
   (`verify-set.mjs`, built with only Node's built-in `crypto`, no npm dependencies — the same
   style as Chapter 04's `make-dpop-proof.mjs`).
7. Acks the SET (`ack` in the next poll body) and polls again to show the queue is now empty.

### Sample output (captured from an actual run against a freshly imported realm)

```
=== 0. One-time setup: assign ssf.read/ssf.manage optional scopes to kc-ssf-receiver ===
assign ssf.manage -> HTTP 204
assign ssf.read -> HTTP 204

=== 1. SSF discovery document ===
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
    "critical_subject_members": ["user"],
    "default_subjects": "NONE",
    "authorization_schemes": [{"spec_urn": "urn:ietf:rfc:6749"}]
}

=== 2. Register a POLL stream for the session-revoked CAEP event ===
{
    "stream_id": "da271cff-5b58-4cd6-9dba-af51dc019fcd",
    "iss": "http://localhost:8080/realms/kc-features-demo",
    "aud": ["kc-ssf-receiver/da271cff-5b58-4cd6-9dba-af51dc019fcd"],
    "events_supported": [
        "https://schemas.openid.net/secevent/risc/event-type/account-disabled",
        "https://schemas.openid.net/secevent/caep/event-type/credential-change",
        "https://schemas.openid.net/secevent/risc/event-type/account-purged",
        "https://schemas.openid.net/secevent/caep/event-type/session-revoked",
        "https://schemas.openid.net/secevent/risc/event-type/account-enabled"
    ],
    "events_requested": ["https://schemas.openid.net/secevent/caep/event-type/session-revoked"],
    "events_delivered": ["https://schemas.openid.net/secevent/caep/event-type/session-revoked"],
    "delivery": {
        "method": "urn:ietf:rfc:8936",
        "endpoint_url": "http://localhost:8080/realms/kc-features-demo/ssf/transmitter/receivers/kc-ssf-receiver/streams/da271cff-5b58-4cd6-9dba-af51dc019fcd/poll"
    },
    "min_verification_interval": 60,
    "description": "Chapter 15 demo stream"
}

=== 3. Log alice in and subscribe her as an SSF subject (default_subjects is NONE) ===
alice's sub: 298c7611-0b29-4de9-8bfb-dd327d953ac7
{}
subjects/add -> HTTP 200

=== 4. Trigger the underlying action: log alice out ===
logout -> HTTP 204

=== 5. Poll the stream: the dispatcher should have enqueued a signed SET ===
{
    "sets": {
        "779a65fd-48f3-8b2a-f5eb-f50aaad3a54a": "eyJhbGciOiJSUzI1NiIsInR5cCIgOiAic2VjZXZlbnQrand0Iiwia2lkIiA6ICItT3VYLVhjNTBVajJUbllYZG5ucHBVMTc4M1Z1TFhWdU9TUHI0Rm8xWHVzIn0...(truncated)"
    },
    "moreAvailable": false
}

=== 6. Decode + cryptographically verify the SET's RS256 signature against the realm's JWKS ===
header: {
  "alg": "RS256",
  "typ": "secevent+jwt",
  "kid": "-OuX-Xc50Uj2TnYXdnnppU1783VuLXVuOSPr4Fo1Xus"
}
payload: {
  "jti": "779a65fd-48f3-8b2a-f5eb-f50aaad3a54a",
  "iss": "http://localhost:8080/realms/kc-features-demo",
  "iat": 1798611636,
  "aud": "kc-ssf-receiver/da271cff-5b58-4cd6-9dba-af51dc019fcd",
  "events": {
    "https://schemas.openid.net/secevent/caep/event-type/session-revoked": {
      "event_timestamp": 1798611636,
      "initiating_entity": "user",
      "reason_admin": {"en": "User logout"}
    }
  },
  "sub_id": {
    "format": "complex",
    "user": {
      "format": "iss_sub",
      "iss": "http://localhost:8080/realms/kc-features-demo",
      "sub": "298c7611-0b29-4de9-8bfb-dd327d953ac7"
    },
    "session": {"format": "opaque", "id": "TBxCBHTq0_o0VWYRFT52WvcT"}
  },
  "txn": "21fee9ab-9a4d-4705-8557-8a185028bfec"
}
signature valid (RS256, kid=-OuX-Xc50Uj2TnYXdnnppU1783VuLXVuOSPr4Fo1Xus): true

=== 7. Ack the SET and poll again -- the queue should now be empty ===
{
    "sets": {},
    "moreAvailable": false
}
```

(Full, untruncated output — including the complete base64url SET — is reproducible by running the
script; it's trimmed above only for readability.)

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
