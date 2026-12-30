# Chapter 16: OpenID AuthZEN Authorization API 1.0

[OpenID AuthZEN Authorization API 1.0](https://openid.net/specs/authorization-api-1_0.html) is a
standards-shaped **decision API**: instead of every application inventing its own
"can this subject do this action on this resource?" endpoint and payload shape, AuthZEN defines one
HTTP contract — `subject` / `resource` / `action` (+ optional `context`) in, `{"decision": true|false}`
out — so any **Policy Enforcement Point (PEP)** (an app, gateway, or sidecar) can ask any
**Policy Decision Point (PDP)** the same question the same way. Keycloak 26.7+ can act as that PDP.

Crucially, **AuthZEN does not add a new policy engine to Keycloak**. It's a standards-compliant
front door onto the **Authorization Services** engine Keycloak has had since well before 26.7 —
the same resource/scope/policy/permission model used by UMA-protected APIs and FGAP (Chapter 9).
An AuthZEN evaluation request is translated directly onto that existing model:

| AuthZEN request field | Authorization Services concept |
|---|---|
| `resource.id`         | the configured **resource**'s `name` (not its internal UUID) |
| `resource.type`       | that resource's configured `type` |
| `action.name`         | a configured **authorization scope**'s `name` |
| `subject`             | resolved to a Keycloak **user** or **client**, then evaluated against whichever **policies** back the **permission** tying that resource+scope together |

So configuring AuthZEN is just configuring ordinary Authorization Services objects on a client that
has "Authorization Enabled" — there is nothing AuthZEN-specific to declare per resource/policy. The
bearer token used to call the AuthZEN endpoints must belong to that same authorization-enabled
client (see "Gotchas" below for why this matters on 26.8+).

## Version and feature-flag decision

AuthZEN support landed as an **experimental** feature (`Profile.Feature.AUTHZEN`, flag `authzen`)
in upstream Keycloak **26.7.0**, same as Chapter 15's SSF Transmitter support. It is not present in
RHBK 26.6 at all, and remains experimental even in upstream 26.8. This chapter therefore uses
**community Keycloak 26.8.2** with the feature explicitly enabled:

```
podman-compose -f ../podman-compose.yml -f podman-compose.authzen.yml up -d
```

(`podman-compose.authzen.yml` overrides the image to `quay.io/keycloak/keycloak:26.8.2` and the
command to `start-dev --import-realm --features=authzen`.) Confirmed at runtime: the server log on
startup logs `WARN [org.keycloak.common.Profile] Experimental features enabled: authzen:v1`.
Attempting the realm import against the pinned RHBK 26.6 image gives no AuthZEN endpoints at all —
`--features=authzen` isn't a recognized value on that build.

## What's in the realm

**`realm-exports/kc-features-demo.json`:**
- **`kc-authzen-pdp`**: a new confidential, service-account-only client with
  `authorizationServicesEnabled: true` — this is the one client-level setting AuthZEN actually
  needs. It gets a client-credentials grant like any other service account; nothing about its
  client definition mentions AuthZEN by name.

**Not in the export, created live instead** (Setup step 0): the Authorization Services objects
backing the demo —
- two **scopes**, `read` and `approve`;
- one **resource**, `quarterly-report` (type `document`), associated with both scopes;
- two **role policies**, `kc-user-policy` (realm role `kc-user`, already seeded in the base realm
  — `alice` and `bob` both have it) and `kc-admin-policy` (realm role `kc-admin` — only `alice`
  has it);
- two **scope permissions**: `read-document-permission` (scope `read`, backed by
  `kc-user-policy` — anyone with `kc-user` can read) and `approve-document-permission` (scope
  `approve`, backed by `kc-admin-policy` — only `kc-admin` holders can approve).

These aren't baked into the realm JSON for the same reason Chapter 9's FGAP permission isn't: the
Authorization Services admin REST API is the natural, idiomatic way to build this up (it's also how
Keycloak's own [AuthZEN playground](https://github.com/keycloak/keycloak-playground/tree/main/authzen)
sets up its demo realm, over `kcadm.sh`), and realm-export JSON for `authorizationSettings` is
verbose and easy to get subtly wrong by hand. Setup step 0 below does this once per fresh import.

This gives two users with genuinely different outcomes for the *same* action on the *same*
resource: `alice` (`kc-admin` + `kc-user`) can `approve` the `quarterly-report`; `bob` (`kc-user`
only) cannot — a real ALLOW/DENY pair driven by the pre-existing realm-role split, not a
hand-picked special case.

## Setup

```
podman-compose -f podman-compose.yml -f 16-authzen/podman-compose.authzen.yml up -d
cd 16-authzen
```

The full sequence below is also captured in `./authzen-demo.sh` if you'd rather run it in one
shot. Otherwise, work through the numbered steps below one at a time — each is a small,
self-contained `curl` snippet you can paste into your terminal, carrying forward the shell
variables the next step needs.

```bash
export BASE="http://localhost:8080"
export REALM="kc-features-demo"
export CLIENT_ID="kc-authzen-pdp"
export CLIENT_SECRET="kc-authzen-pdp-secret"
```

## 0. One-time setup: configure Authorization Services on `kc-authzen-pdp`

None of this is AuthZEN-specific — it's ordinary Authorization Services config (scopes, a
resource, role policies, scope permissions) applied over the admin REST API, the same way
Keycloak's own [AuthZEN playground](https://github.com/keycloak/keycloak-playground/tree/main/authzen)
sets up its demo realm. It can't be declared in the realm export up front for the same reason
Chapter 9's FGAP permission isn't (see "What's in the realm" above), so a fresh realm needs this
one-time setup before any decision call below will return anything but a blanket deny.

```bash
ADMIN_TOKEN=$(curl -s -X POST "$BASE/realms/master/protocol/openid-connect/token" \
  -d grant_type=password -d client_id=admin-cli -d username=admin -d password=admin \
  | jq -r .access_token)

CID=$(curl -s -H "Authorization: Bearer $ADMIN_TOKEN" \
  "$BASE/admin/realms/$REALM/clients?clientId=$CLIENT_ID" | jq -r '.[0].id')
echo "kc-authzen-pdp internal client id: $CID"

AUTHZ="$BASE/admin/realms/$REALM/clients/$CID/authz/resource-server"

# scopes: read, approve
curl -s -o /dev/null -w "create scope 'read'    -> HTTP %{http_code}\n" -X POST "$AUTHZ/scope" \
  -H "Authorization: Bearer $ADMIN_TOKEN" -H "Content-Type: application/json" -d '{"name":"read"}'
curl -s -o /dev/null -w "create scope 'approve' -> HTTP %{http_code}\n" -X POST "$AUTHZ/scope" \
  -H "Authorization: Bearer $ADMIN_TOKEN" -H "Content-Type: application/json" -d '{"name":"approve"}'

# resource: quarterly-report (type=document, scopes=read+approve)
curl -s -o /dev/null -w "create resource 'quarterly-report' -> HTTP %{http_code}\n" -X POST "$AUTHZ/resource" \
  -H "Authorization: Bearer $ADMIN_TOKEN" -H "Content-Type: application/json" \
  -d '{"name":"quarterly-report","type":"document","scopes":[{"name":"read"},{"name":"approve"}]}'

# role policies: kc-user-policy (role kc-user), kc-admin-policy (role kc-admin)
curl -s -o /dev/null -w "create kc-user-policy  -> HTTP %{http_code}\n" -X POST "$AUTHZ/policy/role" \
  -H "Authorization: Bearer $ADMIN_TOKEN" -H "Content-Type: application/json" \
  -d '{"name":"kc-user-policy","roles":[{"id":"kc-user"}]}'
curl -s -o /dev/null -w "create kc-admin-policy -> HTTP %{http_code}\n" -X POST "$AUTHZ/policy/role" \
  -H "Authorization: Bearer $ADMIN_TOKEN" -H "Content-Type: application/json" \
  -d '{"name":"kc-admin-policy","roles":[{"id":"kc-admin"}]}'

# scope permissions: read-document-permission (kc-user-policy), approve-document-permission (kc-admin-policy)
curl -s -o /dev/null -w "create read-document-permission    -> HTTP %{http_code}\n" -X POST "$AUTHZ/permission/scope" \
  -H "Authorization: Bearer $ADMIN_TOKEN" -H "Content-Type: application/json" \
  -d '{"name":"read-document-permission","resources":["quarterly-report"],"scopes":["read"],"policies":["kc-user-policy"],"decisionStrategy":"AFFIRMATIVE"}'
curl -s -o /dev/null -w "create approve-document-permission -> HTTP %{http_code}\n" -X POST "$AUTHZ/permission/scope" \
  -H "Authorization: Bearer $ADMIN_TOKEN" -H "Content-Type: application/json" \
  -d '{"name":"approve-document-permission","resources":["quarterly-report"],"scopes":["approve"],"policies":["kc-admin-policy"],"decisionStrategy":"AFFIRMATIVE"}'
```

**Actual output:**

```
kc-authzen-pdp internal client id: 61b7efd5-5598-4c68-a2cc-4145ba8b5e4c
create scope 'read'    -> HTTP 201
create scope 'approve' -> HTTP 201
create resource 'quarterly-report' -> HTTP 201
create kc-user-policy  -> HTTP 201
create kc-admin-policy -> HTTP 201
create read-document-permission    -> HTTP 201
create approve-document-permission -> HTTP 201
```

## 1. Fetch the AuthZEN discovery document

Three URLs: the PDP identity (the realm's issuer URL) and the two decision endpoints this chapter
exercises below.

```bash
curl -s "$BASE/realms/$REALM/.well-known/authzen-configuration" | jq
```

**Actual output:**

```json
{
  "policy_decision_point": "http://localhost:8080/realms/kc-features-demo",
  "access_evaluation_endpoint": "http://localhost:8080/realms/kc-features-demo/authzen/access/v1/evaluation",
  "access_evaluations_endpoint": "http://localhost:8080/realms/kc-features-demo/authzen/access/v1/evaluations"
}
```

## 2. Get `kc-authzen-pdp`'s own bearer token

Every AuthZEN call below authenticates with this client-credentials token. As step 7 shows later,
it specifically has to be *this* client's token — not just any valid access token in the realm.

```bash
PDP_TOKEN=$(curl -s -X POST "$BASE/realms/$REALM/protocol/openid-connect/token" \
  -d grant_type=client_credentials -d client_id="$CLIENT_ID" -d client_secret="$CLIENT_SECRET" \
  | jq -r .access_token)
echo "access_token acquired (${#PDP_TOKEN} chars)"
```

**Actual output:**

```
access_token acquired (1359 chars)
```

## 3. ALLOW — can `alice` (`kc-admin` + `kc-user`) approve the `quarterly-report`?

This is the AuthZEN spec's request shape verbatim: `subject`/`resource`/`action` in,
`{"decision": ...}` out. `alice` holds `kc-admin`, which backs `approve-document-permission`.

```bash
curl -s -X POST "$BASE/realms/$REALM/authzen/access/v1/evaluation" \
  -H "Authorization: Bearer $PDP_TOKEN" -H "Content-Type: application/json" \
  -H "X-Request-ID: ch16-allow-demo" \
  -d '{
    "subject": {"type": "user", "id": "username:alice"},
    "resource": {"type": "document", "id": "quarterly-report"},
    "action": {"name": "approve"}
  }' -w '\nHTTP %{http_code}\n'
```

**Actual output:**

```
{"decision":true}
HTTP 200
```

## 4. DENY — can `bob` (`kc-user` only) approve the `quarterly-report`?

Same resource and action, different subject. `bob` lacks `kc-admin`, so
`approve-document-permission`'s role policy denies him — same request shape, opposite answer.

```bash
curl -s -X POST "$BASE/realms/$REALM/authzen/access/v1/evaluation" \
  -H "Authorization: Bearer $PDP_TOKEN" -H "Content-Type: application/json" \
  -H "X-Request-ID: ch16-deny-demo" \
  -d '{
    "subject": {"type": "user", "id": "username:bob"},
    "resource": {"type": "document", "id": "quarterly-report"},
    "action": {"name": "approve"}
  }' -w '\nHTTP %{http_code}\n'
```

**Actual output:**

```
{"decision":false}
HTTP 200
```

## 5. Batch (Evaluations API) — `alice`: `read` AND `approve`

The Evaluations API fixes `subject`/`resource` once and asks about several actions in one round
trip. `alice` holds both `kc-user` and `kc-admin`, so both come back `true`.

```bash
curl -s -X POST "$BASE/realms/$REALM/authzen/access/v1/evaluations" \
  -H "Authorization: Bearer $PDP_TOKEN" -H "Content-Type: application/json" \
  -d '{
    "subject": {"type": "user", "id": "username:alice"},
    "resource": {"type": "document", "id": "quarterly-report"},
    "evaluations": [
      {"action": {"name": "read"}},
      {"action": {"name": "approve"}}
    ]
  }' | jq
```

**Actual output:**

```json
{
  "evaluations": [
    {
      "decision": true
    },
    {
      "decision": true
    }
  ]
}
```

## 6. Batch (Evaluations API) — `bob`: `read` AND `approve`

Same batch shape, `bob` as subject: `read` is still `true` (he has `kc-user`), but `approve` is
`false` (no `kc-admin`) — a genuine ALLOW/DENY split within one batch response.

```bash
curl -s -X POST "$BASE/realms/$REALM/authzen/access/v1/evaluations" \
  -H "Authorization: Bearer $PDP_TOKEN" -H "Content-Type: application/json" \
  -d '{
    "subject": {"type": "user", "id": "username:bob"},
    "resource": {"type": "document", "id": "quarterly-report"},
    "evaluations": [
      {"action": {"name": "read"}},
      {"action": {"name": "approve"}}
    ]
  }' | jq
```

**Actual output:**

```json
{
  "evaluations": [
    {
      "decision": true
    },
    {
      "decision": false
    }
  ]
}
```

## 7. Rejected: a user's own access token isn't accepted

On 26.8+ the bearer token must belong to a confidential client with Authorization Services
enabled — `alice`'s own access token (from the public `kc-basics-client`) is rejected outright,
even though it's a perfectly valid token for other purposes. See "Gotchas" below.

```bash
USER_TOKEN=$(curl -s -X POST "$BASE/realms/$REALM/protocol/openid-connect/token" \
  -d grant_type=password -d client_id=kc-basics-client -d username=alice -d password=alice-password \
  | jq -r .access_token)
curl -s -X POST "$BASE/realms/$REALM/authzen/access/v1/evaluation" \
  -H "Authorization: Bearer $USER_TOKEN" -H "Content-Type: application/json" \
  -d '{
    "subject": {"type": "user", "id": "username:alice"},
    "resource": {"type": "document", "id": "quarterly-report"},
    "action": {"name": "approve"}
  }' -w '\nHTTP %{http_code}\n'
```

**Actual output:**

```
{"error":"HTTP 401 Unauthorized"}
HTTP 401
```

## Cleanup

```
podman-compose -f podman-compose.yml -f 16-authzen/podman-compose.authzen.yml down -v
```

## Key facts and gotchas discovered along the way

- **Endpoints** (realm-scoped, matching this repo's `KC_HTTP_RELATIVE_PATH`-free deployment):
  - Discovery: `GET /realms/{realm}/.well-known/authzen-configuration`
  - Single decision: `POST /realms/{realm}/authzen/access/v1/evaluation`
  - Batch decisions: `POST /realms/{realm}/authzen/access/v1/evaluations`
- **The bearer token must belong to the authorization-enabled client itself**, not just any valid
  access token in the realm. Confirmed above (step 7): `alice`'s own access token
  (`kc-basics-client`, a public client with no Authorization Services) is rejected with a flat
  `401 {"error":"HTTP 401 Unauthorized"}` even though it's a perfectly valid token for other
  purposes. Per Keycloak's docs, this got *stricter* between versions: a user's token was accepted
  in 26.7.0, but from **26.8.0 onward** the token must be issued to a confidential client with
  Authorization Services enabled — this chapter runs 26.8.2, so only `kc-authzen-pdp`'s own
  client-credentials token works.
- **Subject resolution is deliberately lenient, which is itself a gotcha.** `subject.id` without a
  prefix is tried as a UUID first, then falls back to username. Explicit prefixes
  (`username:`, `id:`, `email:`) force a specific lookup — this chapter uses `username:` throughout
  for clarity. **An unresolved subject is not an error**: it comes back `200 OK` with
  `{"decision": false}`, identical in shape to a real policy denial. A typo'd username silently
  looks like "this user isn't allowed," not "this user doesn't exist" — worth remembering before
  trusting a `false` decision at face value.
- **`resource.id` is the Authorization Services resource's *name*, not its internal UUID** — e.g.
  `quarterly-report`, exactly as created via `POST .../authz/resource-server/resource`. Likewise
  `action.name` is a *scope name* (`read`, `approve`), not a scope ID. Both are stable, human-chosen
  identifiers, which is what makes an AuthZEN request payload portable and non-Keycloak-internal.
- **No new policy engine, no new policy type.** `kc-user-policy`/`kc-admin-policy` here are
  ordinary **role policies** — the exact same `POST .../authz/resource-server/policy/role` any
  Authorization Services client would use. Group, client, user, time, and JavaScript policies all
  work identically underneath an AuthZEN-fronted permission; AuthZEN only changes how the decision
  is *asked for*, never how it's computed.
- **The Evaluations API (batch) lets `action`/`resource` be set once and overridden per item** —
  step 5/6 above fix `resource` at the top level and vary only `action` per entry. `options.
  evaluations_semantic` (`execute_all` default, `deny_on_first_deny`, `permit_on_first_permit`) can
  short-circuit the batch; this chapter's two calls both use the `execute_all` default so every
  item is always evaluated and reported.
- **AuthZEN is marked experimental through 26.8** — Keycloak's own docs warn "do not use this
  feature in production environments." The Search APIs from the AuthZEN 1.0 spec (listing which
  resources/subjects/actions satisfy a partial query) are **not yet implemented** as of 26.8.2 —
  only the Evaluation and Evaluations APIs exist.

## Specifications implemented

- [OpenID AuthZEN Authorization API 1.0](https://openid.net/specs/authorization-api-1_0.html) —
  Evaluation and Evaluations APIs (Search APIs not yet implemented by Keycloak).
- Keycloak's own reference: [AuthZEN Authorization](https://www.keycloak.org/securing-apps/authzen-authorization)
  docs and the [`keycloak-playground/authzen`](https://github.com/keycloak/keycloak-playground/tree/main/authzen)
  demo this chapter's realm config pattern follows.
