# Chapter 17: Native SCIM 2.0 API

[SCIM 2.0](https://datatracker.ietf.org/doc/html/rfc7644) (System for Cross-domain Identity
Management) is the de-facto standard HR/IdP-to-application **provisioning** protocol: an external
system of record (Entra ID, Okta, Workday, an HR tool) `POST`s/`PATCH`es standard-shaped `User` and
`Group` JSON resources into an application so it doesn't have to build a bespoke onboarding
integration per customer. Keycloak 26.6+ can be that application: it ships a **native SCIM 2.0
server**, mounted per-realm at `/realms/{realm}/scim/v2`, implementing the core `/Users` and
`/Groups` resource endpoints plus the usual SCIM discovery endpoints
(`/ServiceProviderConfig`, `/ResourceTypes`, `/Schemas`).

This is **inbound provisioning only**. An external system pushes users/groups *into* Keycloak over
this API; Keycloak does not turn around and push its own users out to some other SCIM-speaking
service — there is no outbound/"push" SCIM client feature. Everything in this chapter calls
Keycloak's SCIM endpoints directly with `curl`, standing in for that external IdP/HR system.

## Version and feature-flag decision

The native SCIM API's status changed release over release:

| Version | Status | How to enable |
|---|---|---|
| Keycloak 26.6.0 | **Experimental** (`Profile.Feature.SCIM`, flag `scim-api`) | `--features=scim-api` at server start, *and* a per-realm opt-in |
| Keycloak 26.7.x | **Preview** | `--features=preview` or `--features=scim-api`, *and* the per-realm opt-in |
| Keycloak 26.8.0+ | **Supported**, server flag **on by default** | no server flag needed — just the per-realm opt-in |

Across every one of these versions the actual **per-realm opt-in** is the same realm attribute,
`scimApiEnabled` (exposed in the Admin Console as the "SCIM API" toggle under Realm settings →
General, which reveals a "SCIM Endpoint" link once turned on). Server-level enablement only
controls whether the SCIM REST providers are registered in the server at all; the realm attribute
controls whether a given realm exposes them.

**Confirmed at runtime for this chapter**: unlike Chapters 15 (SSF) and 16 (AuthZEN), this chapter
does **not** need community Keycloak. RHBK 26.6.10 (`registry.redhat.io/rhbk/keycloak-rhel9:26.6`,
the same image this project uses everywhere else) already ships the `scim-api` experimental
feature — starting it with `--features=scim-api` logs
`WARN [org.keycloak.common.Profile] Experimental features enabled: scim-api:v1`, and with
`scimApiEnabled: true` set on the realm, `/scim/v2/Users` and `/scim/v2/Groups` behave exactly as
the upstream 26.8 "supported" docs describe (same schema shapes, same `ServiceProviderConfig`
capability flags). This chapter therefore only adds the feature flag on top of the base RHBK 26.6
image/command — no image swap:

```
podman-compose -f ../podman-compose.yml -f podman-compose.scim.yml up -d
```

(`podman-compose.scim.yml` overrides only the `command` to
`start-dev --import-realm --features=scim-api`; the image stays
`registry.redhat.io/rhbk/keycloak-rhel9:26.6`.)

## What's in the realm

**`realm-exports/kc-features-demo.json`:**
- **`scimApiEnabled: true`** at the realm level — the per-realm opt-in described above. Without
  this, `scim-api` could be enabled server-wide and `/realms/kc-features-demo/scim/v2/*` would
  still 404/reject.
- **`kc-scim-client`**: a confidential, service-account-only client standing in for the external
  IdP/HR system. `fullScopeAllowed` is explicitly set to `false` (the SCIM docs call leaving it
  `true` deprecated/unnecessary for this client), and it carries one `oidc-audience-mapper`
  protocol mapper whose `included.custom.audience` is the realm's exact SCIM base URL
  (`http://localhost:8080/realms/kc-features-demo/scim/v2`) — the SCIM endpoints check the access
  token's audience against this URL (scheme/host/port/path, exactly), so without this mapper every
  SCIM call would be rejected even with the right roles.
- **`service-account-kc-scim-client`** (the client's service account user) and a top-level
  **`clientScopeMappings`** entry both grant it the `realm-management` client roles
  `manage-users` (full read/write on users and groups via SCIM) and `view-realm` (needed for the
  discovery endpoints — `/ServiceProviderConfig`, `/ResourceTypes`, `/Schemas`). Both the direct
  role assignment *and* the client scope mapping are needed: the effective token only carries the
  intersection of "roles assigned to the service account user" and "roles in the client's own
  scope," so skipping either one yields a token missing these roles.

Users/groups created *by* the SCIM walkthrough itself (`carol`, `scim-provisioned-team`) are
**not** in the export — provisioning them live is the entire point of this chapter.

## Setup

```
podman-compose -f podman-compose.yml -f 17-scim/podman-compose.scim.yml up -d
cd 17-scim
```

The full sequence below is also captured in `./scim-demo.sh` if you'd rather run it in one shot.
Otherwise, work through the numbered steps below one at a time — each is a small, self-contained
`curl` snippet you can paste into your terminal, carrying forward the shell variables the next
step needs.

```bash
export BASE="http://localhost:8080"
export REALM="kc-features-demo"
export CLIENT_ID="kc-scim-client"
export CLIENT_SECRET="kc-scim-client-secret"
export SCIM="$BASE/realms/$REALM/scim/v2"
```

## 1. Get `kc-scim-client`'s bearer token

Every SCIM call below authenticates with this client-credentials token — the audience mapper baked
into the realm export (see "What's in the realm") is what lets this token pass SCIM's audience
check.

```bash
SCIM_TOKEN=$(curl -s -X POST "$BASE/realms/$REALM/protocol/openid-connect/token" \
  -d grant_type=client_credentials -d client_id="$CLIENT_ID" -d client_secret="$CLIENT_SECRET" \
  | jq -r .access_token)
echo "access_token acquired (${#SCIM_TOKEN} chars)"
```

**Actual output:**

```
access_token acquired (1125 chars)
```

## 2. Fetch `ServiceProviderConfig` — confirm what this server supports

This is the standard SCIM capability-discovery endpoint. Note `"changePassword": {"supported":
false}` up front — the server itself advertises that password changes aren't part of its SCIM
surface.

```bash
curl -s "$SCIM/ServiceProviderConfig" -H "Authorization: Bearer $SCIM_TOKEN" | jq
```

**Actual output:**

```json
{
  "schemas": ["urn:ietf:params:scim:schemas:core:2.0:ServiceProviderConfig"],
  "id": "",
  "meta": {
    "resourceType": "ServiceProviderConfig",
    "created": "2026-12-30T08:25:02.220Z",
    "location": "http://localhost:8080/realms/kc-features-demo/scim/v2/ServiceProviderConfig"
  },
  "patch": { "supported": true },
  "bulk": { "supported": false, "maxOperations": 0, "maxPayloadSize": 0 },
  "filter": { "supported": true, "maxResults": 0 },
  "changePassword": { "supported": false },
  "sort": { "supported": false },
  "etag": { "supported": false },
  "authenticationSchemes": [
    {
      "type": "oauthbearertoken",
      "name": "OAuth Bearer Token",
      "description": "Authentication scheme using the OAuth Bearer Token standard",
      "specUri": "https://tools.ietf.org/html/rfc6750"
    }
  ]
}
```

## 3. Create a user via `POST /scim/v2/Users`

This is the shape an external HR/IdP system would send to onboard a new employee: core SCIM User
schema, a name, and a multivalued `emails` array.

```bash
curl -s -X POST "$SCIM/Users" -H "Authorization: Bearer $SCIM_TOKEN" -H "Content-Type: application/scim+json" \
  -d '{
    "schemas": ["urn:ietf:params:scim:schemas:core:2.0:User"],
    "userName": "carol",
    "name": {"givenName": "Carol", "familyName": "Scim"},
    "emails": [{"value": "carol@kc-features-demo.local", "type": "work", "primary": true}],
    "active": true
  }' -w '\nHTTP %{http_code}\n'
```

**Actual output:**

```json
{"schemas":["urn:ietf:params:scim:schemas:core:2.0:User"],"id":"f3322a0e-8307-498c-8f5a-f96d67e1eefa","meta":{"resourceType":"User","created":"2026-12-30T08:25:08.276Z","lastModified":"2026-12-30T08:25:08.276Z","location":"http://localhost:8080/realms/kc-features-demo/scim/v2/Users/f3322a0e-8307-498c-8f5a-f96d67e1eefa"},"userName":"carol","name":{"formatted":" Carol  Scim ","familyName":"Scim","givenName":"Carol"},"active":true,"emails":[{"value":"carol@kc-features-demo.local","type":"work","primary":true}]}
HTTP 201
```

```bash
export CAROL_ID="f3322a0e-8307-498c-8f5a-f96d67e1eefa"   # .id from the response above
```

`carol` is now a completely ordinary Keycloak user — she shows up in the Admin Console and over
the regular admin REST API exactly like any user created by hand; SCIM is just another way in.

## 4. List users via `GET /scim/v2/Users` (with a filter)

SCIM's standard filter syntax works for lookups — useful for an external system that only has a
`userName` and needs the Keycloak-internal SCIM `id`.

```bash
curl -s -G "$SCIM/Users" -H "Authorization: Bearer $SCIM_TOKEN" \
  --data-urlencode 'filter=userName eq "carol"' | jq
```

**Actual output:**

```json
{
  "schemas": ["urn:ietf:params:scim:api:messages:2.0:ListResponse"],
  "totalResults": 1,
  "Resources": [
    {
      "schemas": ["urn:ietf:params:scim:schemas:core:2.0:User"],
      "id": "f3322a0e-8307-498c-8f5a-f96d67e1eefa",
      "meta": {
        "resourceType": "User",
        "created": "2026-12-30T08:25:08.276Z",
        "lastModified": "2026-12-30T08:25:08.276Z",
        "location": "http://localhost:8080/realms/kc-features-demo/scim/v2/Users/f3322a0e-8307-498c-8f5a-f96d67e1eefa"
      },
      "userName": "carol",
      "name": { "formatted": " Carol  Scim ", "familyName": "Scim", "givenName": "Carol" },
      "active": true,
      "emails": [{ "value": "carol@kc-features-demo.local", "type": "work", "primary": true }]
    }
  ],
  "startIndex": 1,
  "itemsPerPage": 1
}
```

## 5. PATCH the user — update an attribute

Standard SCIM `PatchOp`: `carol` gets married and HR updates her surname.

```bash
curl -s -X PATCH "$SCIM/Users/$CAROL_ID" -H "Authorization: Bearer $SCIM_TOKEN" -H "Content-Type: application/scim+json" \
  -d '{
    "schemas": ["urn:ietf:params:scim:api:messages:2.0:PatchOp"],
    "Operations": [
      {"op": "replace", "path": "name.familyName", "value": "Scimerton"},
      {"op": "replace", "path": "title", "value": "Provisioned via SCIM"}
    ]
  }' -w '\nHTTP %{http_code}\n'
```

**Actual output:**

```json
{"schemas":["urn:ietf:params:scim:schemas:core:2.0:User"],"id":"f3322a0e-8307-498c-8f5a-f96d67e1eefa","meta":{"resourceType":"User","created":"2026-12-30T08:25:08.276Z","lastModified":"2026-12-30T08:25:08.276Z","location":"http://localhost:8080/realms/kc-features-demo/scim/v2/Users/f3322a0e-8307-498c-8f5a-f96d67e1eefa/f3322a0e-8307-498c-8f5a-f96d67e1eefa"},"userName":"carol","name":{"formatted":" Carol  Scimerton ","familyName":"Scimerton","givenName":"Carol"},"active":true,"emails":[{"value":"carol@kc-features-demo.local","type":"work","primary":true}]}
HTTP 200
```

`name.familyName` took (`Scim` → `Scimerton`); `title` was silently dropped — Keycloak's SCIM user
mapping is driven by the realm's **User Profile** configuration, and `title` isn't a mapped
attribute in this realm's default profile. See "Gotchas" below for the stray duplicated `id` in
`meta.location`, a cosmetic quirk observed on every PATCH response in this build.

## 6. Explicitly confirm: password cannot be set or updated via SCIM

Step 2 already showed `ServiceProviderConfig` advertising `"changePassword": {"supported":
false}`. Here's what actually happens if a provisioning client tries anyway: a `PATCH` with a
`password` operation is **silently accepted (`HTTP 200`) and silently ignored** — no error, but
also no credential is created or changed.

```bash
curl -s -X PATCH "$SCIM/Users/$CAROL_ID" -H "Authorization: Bearer $SCIM_TOKEN" -H "Content-Type: application/scim+json" \
  -d '{
    "schemas": ["urn:ietf:params:scim:api:messages:2.0:PatchOp"],
    "Operations": [
      {"op": "replace", "path": "password", "value": "SuperSecret123!"}
    ]
  }' -w '\nHTTP %{http_code}\n'

# Prove it: carol still has no usable credential, so a normal login with that
# "set" password fails exactly as if the PATCH had never been sent.
curl -s -X POST "$BASE/realms/$REALM/protocol/openid-connect/token" \
  -d grant_type=password -d client_id=kc-basics-client -d username=carol -d password=SuperSecret123! \
  -w '\nHTTP %{http_code}\n'
```

**Actual output:**

```json
{"schemas":["urn:ietf:params:scim:schemas:core:2.0:User"],"id":"f3322a0e-8307-498c-8f5a-f96d67e1eefa","meta":{"resourceType":"User","created":"2026-12-30T08:25:08.276Z","lastModified":"2026-12-30T08:25:08.276Z","location":"http://localhost:8080/realms/kc-features-demo/scim/v2/Users/f3322a0e-8307-498c-8f5a-f96d67e1eefa/f3322a0e-8307-498c-8f5a-f96d67e1eefa"},"userName":"carol","name":{"formatted":" Carol  Scimerton ","familyName":"Scimerton","givenName":"Carol"},"active":true,"emails":[{"value":"carol@kc-features-demo.local","type":"work","primary":true}]}
HTTP 200
```
```
{"error":"invalid_grant","error_description":"Invalid user credentials"}
HTTP 400
```

**This is the behavior to design around if you're wiring up a real HR/IdP integration**: SCIM
provisioning in Keycloak creates/updates identity and profile data only. Credentials remain
entirely Keycloak's own concern — set via the Admin Console, the admin REST API, a required
action (e.g. `UPDATE_PASSWORD`), or a federated/brokered login. A PATCH that includes a `password`
field does not fail loudly, so a provisioning client that assumes it "sent" a password will be
wrong without any error telling it so.

## 7. Create a group via `POST /scim/v2/Groups`

Unlike `/Users`, Keycloak's SCIM `/Groups` resource is deliberately minimal — only `displayName`
and `members` are supported attributes. More importantly, **members cannot be set at creation
time**, only added afterward via `PATCH` (step 8). Look up `alice` and `bob`'s SCIM user IDs first
(needed for both the failed attempt below and step 8), then try creating with `members` inline —
it's rejected:

```bash
export BOB_ID=$(curl -s -G "$SCIM/Users" -H "Authorization: Bearer $SCIM_TOKEN" --data-urlencode 'filter=userName eq "bob"' | jq -r '.Resources[0].id')
export ALICE_ID=$(curl -s -G "$SCIM/Users" -H "Authorization: Bearer $SCIM_TOKEN" --data-urlencode 'filter=userName eq "alice"' | jq -r '.Resources[0].id')

curl -s -X POST "$SCIM/Groups" -H "Authorization: Bearer $SCIM_TOKEN" -H "Content-Type: application/scim+json" \
  -d "{\"schemas\":[\"urn:ietf:params:scim:schemas:core:2.0:Group\"],\"displayName\":\"scim-provisioned-team-fail\",\"members\":[{\"value\":\"$BOB_ID\"}]}" \
  -w '\nHTTP %{http_code}\n'
```

**Actual output:**

```json
{"schemas":["urn:ietf:params:scim:api:messages:2.0:Error"],"status":"400","scimType":"invalidSyntax","detail":"Managing members on updates are not supported"}
HTTP 400
```

So the group is created with `displayName` only:

```bash
curl -s -X POST "$SCIM/Groups" -H "Authorization: Bearer $SCIM_TOKEN" -H "Content-Type: application/scim+json" \
  -d '{"schemas":["urn:ietf:params:scim:schemas:core:2.0:Group"],"displayName":"scim-provisioned-team"}' \
  -w '\nHTTP %{http_code}\n'
```

**Actual output:**

```json
{"schemas":["urn:ietf:params:scim:schemas:core:2.0:Group"],"id":"6aec865a-ce8a-4f28-b53b-ecdefd12e6b4","meta":{"resourceType":"Group","created":"2026-12-30T08:25:33.879Z","lastModified":"2026-12-30T08:25:33.879Z","location":"http://localhost:8080/realms/kc-features-demo/scim/v2/Groups/6aec865a-ce8a-4f28-b53b-ecdefd12e6b4"},"displayName":"scim-provisioned-team"}
HTTP 201
```

```bash
export GROUP_ID="6aec865a-ce8a-4f28-b53b-ecdefd12e6b4"   # .id from the response above
```

## 8. PATCH the group — add a multivalued `members` attribute

`PATCH` the group's `members` array (SCIM's textbook multivalued-attribute update) to add both
`alice` and `bob`, using the IDs looked up in step 7.

```bash
curl -s -X PATCH "$SCIM/Groups/$GROUP_ID" -H "Authorization: Bearer $SCIM_TOKEN" -H "Content-Type: application/scim+json" \
  -d "{
    \"schemas\": [\"urn:ietf:params:scim:api:messages:2.0:PatchOp\"],
    \"Operations\": [
      {\"op\": \"add\", \"path\": \"members\", \"value\": [{\"value\": \"$BOB_ID\"}, {\"value\": \"$ALICE_ID\"}]}
    ]
  }" -w '\nHTTP %{http_code}\n'
```

**Actual output:**

```json
{"schemas":["urn:ietf:params:scim:schemas:core:2.0:Group"],"id":"6aec865a-ce8a-4f28-b53b-ecdefd12e6b4","meta":{"resourceType":"Group","created":"2026-12-30T08:25:33.879Z","lastModified":"2026-12-30T08:25:33.879Z","location":"http://localhost:8080/realms/kc-features-demo/scim/v2/Groups/6aec865a-ce8a-4f28-b53b-ecdefd12e6b4/6aec865a-ce8a-4f28-b53b-ecdefd12e6b4"},"displayName":"scim-provisioned-team"}
HTTP 200
```

Note the `200` response body doesn't echo `members` back at all — see step 9 for why that isn't a
sign the PATCH silently failed.

## 9. List groups, and GET the group with `members` explicitly requested

A plain `GET` on the group (and the plain `/Groups` list) omits `members` by default. Requesting
it explicitly via `?attributes=` proves the multivalued attribute actually took:

```bash
curl -s "$SCIM/Groups/$GROUP_ID?attributes=displayName,members" -H "Authorization: Bearer $SCIM_TOKEN" | jq
```

**Actual output:**

```json
{
  "schemas": ["urn:ietf:params:scim:schemas:core:2.0:Group"],
  "id": "6aec865a-ce8a-4f28-b53b-ecdefd12e6b4",
  "meta": {
    "resourceType": "Group",
    "created": "2026-12-30T08:25:33.879Z",
    "lastModified": "2026-12-30T08:25:33.879Z",
    "location": "http://localhost:8080/realms/kc-features-demo/scim/v2/Groups/6aec865a-ce8a-4f28-b53b-ecdefd12e6b4/6aec865a-ce8a-4f28-b53b-ecdefd12e6b4"
  },
  "displayName": "scim-provisioned-team",
  "members": [
    { "value": "5981dd1b-2dbc-457b-8701-42e4ae54c31e", "display": "alice", "type": "User" },
    { "value": "ec1ca907-b683-4d24-bb61-7c5e0661f44c", "display": "bob", "type": "User" }
  ]
}
```

```bash
curl -s "$SCIM/Groups" -H "Authorization: Bearer $SCIM_TOKEN" | jq
```

**Actual output:**

```json
{
  "schemas": ["urn:ietf:params:scim:api:messages:2.0:ListResponse"],
  "totalResults": 3,
  "Resources": [
    {"schemas":["urn:ietf:params:scim:schemas:core:2.0:Group"],"id":"0fb3308e-620a-4f14-bc92-8828360b538d","meta":{"resourceType":"Group","created":"2026-12-30T08:24:43.214Z","lastModified":"2026-12-30T08:24:43.214Z","location":"http://localhost:8080/realms/kc-features-demo/scim/v2/Groups/0fb3308e-620a-4f14-bc92-8828360b538d"},"displayName":"finance"},
    {"schemas":["urn:ietf:params:scim:schemas:core:2.0:Group"],"id":"fbda23ff-bf19-433d-9eb7-633f49fc338c","meta":{"resourceType":"Group","created":"2026-12-30T08:24:43.216Z","lastModified":"2026-12-30T08:24:43.216Z","location":"http://localhost:8080/realms/kc-features-demo/scim/v2/Groups/fbda23ff-bf19-433d-9eb7-633f49fc338c"},"displayName":"ops"},
    {"schemas":["urn:ietf:params:scim:schemas:core:2.0:Group"],"id":"6aec865a-ce8a-4f28-b53b-ecdefd12e6b4","meta":{"resourceType":"Group","created":"2026-12-30T08:25:33.879Z","lastModified":"2026-12-30T08:25:33.879Z","location":"http://localhost:8080/realms/kc-features-demo/scim/v2/Groups/6aec865a-ce8a-4f28-b53b-ecdefd12e6b4"},"displayName":"scim-provisioned-team"}
  ],
  "startIndex": 1,
  "itemsPerPage": 3
}
```

`finance` and `ops` (the pre-existing base-realm groups, not created via SCIM) list right alongside
the new SCIM-provisioned group — SCIM groups are ordinary Keycloak groups, same as SCIM users are
ordinary Keycloak users.

## Cleanup

```
podman-compose -f podman-compose.yml -f 17-scim/podman-compose.scim.yml down -v
```

## Key facts and gotchas discovered along the way

- **RHBK 26.6 does not need community Keycloak for this one.** The `scim-api` experimental flag
  already exists and fully works on RHBK 26.6.10 — confirmed by running the entire walkthrough
  against it with only `--features=scim-api` added. This differs from Chapters 15 and 16, whose
  features genuinely don't exist at all before upstream 26.7.
- **Two separate switches, both required**: the server-level feature flag (`scim-api`, needed
  pre-26.8, on by default from 26.8 onward) and the realm-level `scimApiEnabled` boolean (needed on
  every version, no matter the server flag's state). Flipping only one leaves `/scim/v2/*`
  unreachable.
- **Token audience is strictly checked.** SCIM calls are rejected unless the access token's
  audience matches the realm's SCIM base URL exactly (scheme, host, port, and path) — hence the
  `oidc-audience-mapper` baked into `kc-scim-client`. The effective roles on that token are the
  **intersection** of "roles assigned to the service account user" and "roles granted in the
  client's own dedicated scope" — this chapter's realm export sets up both (a direct
  `clientRoles` assignment on `service-account-kc-scim-client`, and a `clientScopeMappings`
  entry), and skipping either one produces a token that looks fine but fails every SCIM call with
  a flat `401`/`500`.
- **`manage-users` covers user *and* group writes**; `view-realm` is additionally required purely
  for the discovery endpoints (`/ServiceProviderConfig`, `/ResourceTypes`, `/Schemas`) — a
  client only doing `/Users`/`/Groups` CRUD doesn't strictly need `view-realm`, but this chapter
  grants both so the discovery calls in steps 1–2 also work.
- **Password cannot be set or updated via SCIM — confirmed, not assumed** (step 6). A `PATCH`
  containing a `password` operation returns `200 OK` and is **silently ignored**: no error, no
  credential created, and a subsequent login attempt with that "set" password fails exactly as
  before. `ServiceProviderConfig` also advertises this up front via `"changePassword": {"supported":
  false}`. Credential management stays entirely in the Admin Console / admin REST API / required
  actions — never SCIM.
- **This is inbound-only.** Keycloak receives SCIM pushes from an external system (what every curl
  call in this chapter simulates); there is no Keycloak feature that turns around and pushes
  Keycloak's own users/groups out to some other SCIM-speaking service. If you need outbound
  provisioning *from* Keycloak, that has to be built external to Keycloak (e.g. an event
  listener driving your own SCIM client against the target system).
- **Groups are minimal and members can't be set at creation.** The SCIM `Group` resource only
  supports `displayName` and `members` — no custom group attributes. `POST /Groups` with a
  `members` array inline is rejected outright (`400 invalidSyntax`,
  `"Managing members on updates are not supported"`); members can only be added via a follow-up
  `PATCH` with `op: add`, `path: members` (step 7–8).
- **`members` is omitted from `GET` responses by default** — both the single-group `GET` and the
  `/Groups` list leave `members` out unless explicitly requested via `?attributes=members` (or
  `?attributes=displayName,members`, as step 9 does). Don't mistake a `members`-less `GET` response
  for proof that a `PATCH add` silently failed — check the underlying group membership (or
  re-request with `attributes=members`) before concluding that.
- **A cosmetic bug observed in this build**: every `PATCH` response's `meta.location` on both
  `/Users` and `/Groups` has the resource ID duplicated (e.g.
  `.../Users/{id}/{id}` instead of `.../Users/{id}`). `GET`/`POST` responses are unaffected. The
  resource itself updates correctly — only the `location` URL in the PATCH response body is
  malformed. Worth knowing if a provisioning client tries to follow that URL verbatim.
- **Attributes not mapped by the realm's User Profile are silently dropped**, not rejected — step 5
  PATCHed `title` alongside `name.familyName`; the server returned `200` but `title` never appears
  in the response, because it isn't a configured User Profile attribute in this realm. SCIM's user
  mapping rides entirely on whatever attributes the realm's User Profile exposes.
- **SCIM filtering works as `attribute operator "value"`** (e.g. `filter=userName eq "carol"`),
  used throughout this chapter to look up a user's SCIM `id` by `userName` without first knowing
  it — the natural way an external system correlates its own records to Keycloak's.

## Specifications implemented

- [RFC 7643 — SCIM 2.0: Core Schema](https://datatracker.ietf.org/doc/html/rfc7643)
- [RFC 7644 — SCIM 2.0: Protocol](https://datatracker.ietf.org/doc/html/rfc7644) — `/Users`,
  `/Groups`, `/ServiceProviderConfig`, `/ResourceTypes` implemented; bulk operations, sorting, and
  ETags are **not** implemented as of this chapter's tested version.
- Keycloak's own reference: ["SCIM Realm API as an Experimental Feature"](https://www.keycloak.org/2026/04/scim-as-experimental-feature)
  blog post, which this chapter's realm-config pattern (audience mapper, `manage-users`/
  `view-realm` roles) follows.
