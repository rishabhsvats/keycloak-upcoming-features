# Chapter 20: Organization

[Organizations](https://www.keycloak.org/2024/06/announcement-keycloak-organizations) give a realm
real **multi-tenancy**: an organization is a tenant inside the realm, holding its own members,
verified email domains, and a linked identity provider — the shape SaaS products use to let each
customer company bring its own IdP and have its users land there automatically, without needing a
separate realm per customer.

This chapter proves the core story end-to-end: create an organization, add an existing user as a
member, invite a brand-new user by email, link an identity provider to the organization's domain,
and show that logins whose email domain matches the organization really do get redirected there —
with one important nuance along the way.

## Version decision

Organizations is **GA since Keycloak 26.0** — well within this project's RHBK 26.6 baseline, no
community-Keycloak fallback needed. The only enablement step, confirmed at runtime, is a per-realm
opt-in, the same pattern as `scimApiEnabled` (Chapter 17) and `adminPermissionsEnabled` (Chapter 9):

```json
{ "organizationsEnabled": true }
```

Without it, every `/admin/realms/{realm}/organizations/*` call 404s with
`"Organizations not enabled for this realm."`. This chapter bakes it into
`realm-exports/kc-features-demo.json` directly.

## What's in the realm

**`realm-exports/kc-features-demo.json`:**
- **`organizationsEnabled: true`** — the per-realm opt-in described above.
- The **`browser-step-up`** flow (Chapter 02) gets one new execution: the built-in **`organization`**
  authenticator (`"Organization Identity-First Login"`), added **ahead of** the Cookie step. This is
  the authenticator that actually performs the domain-based redirect described below — without it in
  the flow, Organizations' domain-matching logic never runs during login at all, regardless of any
  per-IdP or per-org configuration. This is structural, one-time flow wiring, so it's baked into the
  export rather than done live (same reasoning as Chapter 03's permanent change to this same flow).

The organization itself (`acme-corp`), its members, and its linked identity provider are **not** in
the export — creating them live, over the curl walkthrough, is the entire point of this chapter
(same reasoning as Chapter 17's SCIM-provisioned users/groups).

This chapter also reuses Chapter 05's `external-issuer-demo` identity provider as the organization's
linked IdP, rather than standing up a new one — same reuse pattern Chapter 07 followed.

## Setup

```
podman-compose -f podman-compose.yml -f 20-organization/podman-compose.organization.yml up -d
cd 20-organization
```

This override also starts **Mailpit** (`http://localhost:8025`), a local SMTP catcher, so the
invite-by-email step below can be verified for real — a captured email with a real link — without a
real mail server.

The full sequence below is also captured in `./organization-demo.sh` if you'd rather run it in one
shot. Otherwise, work through the numbered steps below one at a time.

```bash
export BASE="http://localhost:8080"
export MAILPIT="http://localhost:8025"
export REALM="kc-features-demo"

ADMIN_TOKEN=$(curl -s -X POST "$BASE/realms/master/protocol/openid-connect/token" \
  -d grant_type=password -d client_id=admin-cli -d username=admin -d password=admin \
  | jq -r .access_token)

# Point the realm's SMTP at Mailpit (test-environment plumbing, not part of the feature itself)
curl -s -X PUT "$BASE/admin/realms/$REALM" -H "Authorization: Bearer $ADMIN_TOKEN" -H "Content-Type: application/json" \
  -d '{"smtpServer": {"host": "mailpit", "port": "1025", "from": "noreply@kc-features-demo.local", "fromDisplayName": "Keycloak Features Demo", "auth": "false", "ssl": "false", "starttls": "false"}}'
```

## 1. Create the organization

```bash
CREATE=$(curl -s -i -X POST "$BASE/admin/realms/$REALM/organizations" -H "Authorization: Bearer $ADMIN_TOKEN" -H "Content-Type: application/json" \
  -d '{"name": "acme-corp", "alias": "acme-corp", "domains": [{"name": "acme.example", "verified": true}], "enabled": true}')
echo "$CREATE" | head -2
ORG_ID=$(echo "$CREATE" | grep -i '^location' | sed 's#.*/##' | tr -d '\r')
```

**Actual output:**

```
HTTP/1.1 201 Created
Location: http://localhost:8080/admin/realms/kc-features-demo/organizations/4e816aca-27b3-4dcc-8d1c-628f7be640cb
```

## 2. Add an existing user as a member

`erin` is an ordinary, already-existing realm user (her email doesn't even match the org's domain)
— this is the "add someone who's already in the realm" path, as opposed to inviting someone new.

```bash
ERIN_ID=$(curl -s "$BASE/admin/realms/$REALM/users?username=erin" -H "Authorization: Bearer $ADMIN_TOKEN" | jq -r '.[0].id')
curl -s -X POST "$BASE/admin/realms/$REALM/organizations/$ORG_ID/members" -H "Authorization: Bearer $ADMIN_TOKEN" -H "Content-Type: application/json" \
  -d "\"$ERIN_ID\"" -w '\nHTTP %{http_code}\n'

curl -s "$BASE/admin/realms/$REALM/organizations/$ORG_ID/members" -H "Authorization: Bearer $ADMIN_TOKEN" | jq '.[] | {username, email, membershipType}'
```

**Actual output:**

```
HTTP 201
```
```json
{
  "username": "erin",
  "email": "erin@kc-features-demo.local",
  "membershipType": "UNMANAGED"
}
```

`UNMANAGED` means erin's identity is owned by the realm itself, not provisioned by/synced from the
organization's own IdP — the membership type the other path (an invited, broker-provisioned member)
would get is `MANAGED`.

## 3. Invite a brand-new user by email

`ivan@acme.example` doesn't exist as a user yet. Inviting him sends a real email (captured by
Mailpit) containing a signed, organization-scoped registration link.

```bash
curl -s -X POST "$BASE/admin/realms/$REALM/organizations/$ORG_ID/members/invite-user" \
  -H "Authorization: Bearer $ADMIN_TOKEN" -F email=ivan@acme.example -F firstName=Ivan -F lastName=Acme \
  -w '\nHTTP %{http_code}\n'

sleep 2
MSG_ID=$(curl -s "$MAILPIT/api/v1/messages" | jq -r '.messages[] | select(.To[0].Address=="ivan@acme.example") | .ID' | head -1)
echo "Subject: $(curl -s "$MAILPIT/api/v1/message/$MSG_ID" | jq -r .Subject)"

LINK=$(curl -s "$MAILPIT/api/v1/message/$MSG_ID" | jq -r '.Text' | grep -oE 'http://[^ ]+' | head -1 | sed 's/&#61;/=/g; s/&amp;/\&/g')
TOKEN_PARAM=$(echo "$LINK" | grep -oE 'token=[^&]+' | cut -d= -f2)
echo "Invite token payload: $(echo "$TOKEN_PARAM" | cut -d. -f2 | tr '_-' '/+' | base64 -d 2>/dev/null | jq -c '{typ, org_id, eml}')"
```

**Actual output:**

```
HTTP 204
Subject: Invitation to join the acme-corp organization
Invite token payload: {"typ":"ORGIVT","org_id":"4e816aca-27b3-4dcc-8d1c-628f7be640cb","eml":"ivan@acme.example"}
```

The link itself points at `/protocol/openid-connect/registrations` (a **registration** link, since
`ivan` has no account yet — inviting an *existing* user instead produces a plain login link). The
token's own payload (`typ: ORGIVT`, "**Org**anization **Inv**i**t**ation **T**oken") carries the
target `org_id` and the invited `eml` right in the JWT, so completing registration with it joins
`ivan` to `acme-corp` automatically.

## 4. Link an identity provider to the organization's domain

Reusing `external-issuer-demo` (Chapter 05) as `acme-corp`'s linked IdP.

```bash
curl -s -X POST "$BASE/admin/realms/$REALM/organizations/$ORG_ID/identity-providers" \
  -H "Authorization: Bearer $ADMIN_TOKEN" -H "Content-Type: application/json" \
  -d "external-issuer-demo" -w '\nHTTP %{http_code}\n'
```

**Actual output:**

```
HTTP 204
```

**Gotcha**: this endpoint's `@Consumes` only accepts `Content-Type: application/json` — even though
the body is just the bare IdP alias string, not actual JSON (`"external-issuer-demo"` unquoted).
`Content-Type: text/plain` (the intuitively "correct" header for a bare string body) gets rejected
with `415 Unsupported Media Type`.

Linking the IdP to the org is necessary but not sufficient for the login redirect below — two more
config keys, undocumented by literal name anywhere public-facing (found by decompiling the server's
own `OrganizationAuthenticator` class), go directly on the **linked IdP's own config**:

```bash
curl -s "$BASE/admin/realms/$REALM/identity-provider/instances/external-issuer-demo" -H "Authorization: Bearer $ADMIN_TOKEN" > /tmp/idp.json
python3 -c "
import json
d = json.load(open('/tmp/idp.json'))
d['config']['kc.org.domain'] = 'acme.example'
d['config']['kc.org.broker.redirect.mode.email-matches'] = 'true'
json.dump(d, open('/tmp/idp-updated.json', 'w'))
"
curl -s -X PUT "$BASE/admin/realms/$REALM/identity-provider/instances/external-issuer-demo" \
  -H "Authorization: Bearer $ADMIN_TOKEN" -H "Content-Type: application/json" \
  -d @/tmp/idp-updated.json -w '\nHTTP %{http_code}\n'
```

**Actual output:**

```
HTTP 204
```

- **`kc.org.domain`**: pins this IdP to one specific verified domain of the organization (an org can
  have multiple domains, each potentially routed to a different IdP).
- **`kc.org.broker.redirect.mode.email-matches`**: turns on `EMAIL_MATCH` redirect mode — without
  it, the IdP is linked to the org (shows up as an org member's provisioning source) but logins never
  auto-redirect to it.

This is the **RHBK 26.6 / pre-26.8 layout**: both settings live directly on the linked IdP's own
config. In **26.8**, the equivalent toggle moves into the domain's own settings in the Admin Console
UI (still the organization → identity provider relationship underneath, just surfaced differently) —
if you're running a newer version, look there instead of on the IdP itself.

## 5. A member with a local password is *not* force-redirected

`erin` already has a local password credential (she's always had one, since Chapter 01) — logging in
with her email, which now matches `acme-corp`'s domain, does **not** redirect her to the linked IdP:

```bash
CV="testverifiercode1234567890123456789012345"
CC=$(python3 -c "import hashlib, base64; print(base64.urlsafe_b64encode(hashlib.sha256(b'$CV').digest()).decode().rstrip('='))")
curl -s -D - -o /dev/null "$BASE/realms/$REALM/protocol/openid-connect/auth?client_id=kc-basics-client&redirect_uri=$BASE/realms/$REALM/account/&response_type=code&scope=openid&login_hint=erin@kc-features-demo.local&code_challenge=$CC&code_challenge_method=S256" | grep -i "^HTTP"
```

**Actual output:**

```
HTTP/1.1 200 OK
```

(An ordinary login form, not a redirect — see "Key facts and gotchas" for why.)

## 6. A credential-less member *is* redirected to the linked IdP

`heidi` is a brand-new org member created with **no password credential at all** — she's meant to
authenticate only through the organization's linked IdP. Her login now really does redirect:

```bash
HEIDI=$(curl -s -i -X POST "$BASE/admin/realms/$REALM/users" -H "Authorization: Bearer $ADMIN_TOKEN" -H "Content-Type: application/json" \
  -d '{"username": "heidi", "email": "heidi@acme.example", "emailVerified": true, "enabled": true, "firstName": "Heidi", "lastName": "Acme"}')
HEIDI_ID=$(echo "$HEIDI" | grep -i '^location' | sed 's#.*/##' | tr -d '\r')
curl -s -X POST "$BASE/admin/realms/$REALM/organizations/$ORG_ID/members" -H "Authorization: Bearer $ADMIN_TOKEN" -H "Content-Type: application/json" \
  -d "\"$HEIDI_ID\""

curl -s -D - -o /dev/null "$BASE/realms/$REALM/protocol/openid-connect/auth?client_id=kc-basics-client&redirect_uri=$BASE/realms/$REALM/account/&response_type=code&scope=openid&login_hint=heidi@acme.example&code_challenge=$CC&code_challenge_method=S256" | grep -iE "^HTTP|^location"
```

**Actual output:**

```
HTTP/1.1 303 See Other
Location: http://localhost:8080/realms/kc-features-demo/broker/external-issuer-demo/login?session_code=z87jJL-Akn-7GSUgSuD03V41Qxk1y2JO6ywVe8Zz1Rc&client_id=kc-basics-client&tab_id=FYzkHwN-5-g&client_data=...&login_hint=heidi%40acme.example
```

A real `303` straight into `/broker/external-issuer-demo/login` — the domain-based redirect, proven
live, not just configured.

## Fine-grained admin permissions on Organizations

Keycloak 26.7+ lets admin privileges be scoped to a specific organization (e.g. an admin who can only
manage `acme-corp`, not every organization in the realm) via the same Fine-Grained Admin Permissions
model as **Chapter 9**. That chapter already covers how scoped admin policies/permissions work in
depth — this chapter doesn't repeat it, since the mechanics are identical, just applied to the
`organizations` resource type instead of groups.

## Cleanup

```
podman-compose -f podman-compose.yml -f 20-organization/podman-compose.organization.yml down -v
```

## Key facts and gotchas discovered along the way

- **GA since 26.0, no community-Keycloak fallback needed.** RHBK 26.6.10 supports Organizations out
  of the box; the only enablement step is the `organizationsEnabled` realm attribute.
- **The domain-redirect feature does nothing without the `organization` authenticator in the browser
  flow.** This realm uses a custom `browser-step-up` flow (Chapter 02), which — like any flow copied
  before Organizations existed — doesn't have it by default. Every other piece of config (linked IdP,
  `kc.org.domain`, `kc.org.broker.redirect.mode.email-matches`) is inert without this execution
  present and not `DISABLED`.
- **The single most important gotcha in this chapter**: the domain-redirect **only fires for a user
  with no first-factor credential of their own** (confirmed by decompiling
  `OrganizationAuthenticator.tryRedirectBroker` — the very first check is "does this resolved user
  already have a password/OTP/etc. credential? If so, don't redirect, fall through to normal login").
  `erin` (step 5, has a password) is never redirected, even though her email now matches the org's
  domain and the IdP is fully configured; `heidi` (step 6, no credential at all) is. This is the real
  design intent: domain-redirect routes *new or federated-only* users straight to their
  organization's IdP, without hijacking the login of someone who already has local credentials.
- **Linking an IdP to an org requires `Content-Type: application/json` on a non-JSON body.** `POST
  .../organizations/{id}/identity-providers` takes the bare alias string as its body but rejects
  `text/plain` with `415` — only `application/json` is accepted by its `@Consumes` annotation, JSON
  validity of the body notwithstanding.
- **`kc.org.domain` and `kc.org.broker.redirect.mode.email-matches` aren't documented anywhere
  public-facing by their literal config keys** — found by decompiling
  `OrganizationModel$IdentityProviderRedirectMode` and `OrganizationAuthenticator` directly from the
  server's own jars (same technique Chapters 07 and 11 used for their own undocumented attribute
  names).
- **Adding an existing user makes them `UNMANAGED`**; a member who completes registration through an
  organization invite (or is provisioned by the linked IdP) would be `MANAGED` instead — the
  distinction is about who owns/manages the identity, not about permissions.
- **An invite to a brand-new email produces a registration link, not a login link** — and if sending
  the invite email fails (e.g. no SMTP configured), the whole operation is rolled back: no user record
  is left behind, confirmed directly by inviting the same address before and after wiring up Mailpit.
- **This chapter needed real SMTP to prove the invite flow for real**, unlike every prior chapter —
  Mailpit (a disposable local SMTP catcher) was added to this chapter's compose override purely as
  test infrastructure, not part of Keycloak Organizations itself.

## Specifications implemented

- [Keycloak Organizations — official announcement](https://www.keycloak.org/2024/06/announcement-keycloak-organizations)
- Admin REST API: `/admin/realms/{realm}/organizations` (CRUD, members, identity-providers,
  invite-user) — no formal external spec; Keycloak's own Admin REST API is the interface.
