# Chapter 07: JWT Authorization Grant

**JWT Authorization Grant (RFC 7523)** lets a client trade an externally-issued, signed JWT for a
Keycloak access token in one token-endpoint call — `grant_type=urn:ietf:params:oauth:grant-type:
jwt-bearer`, the JWT itself in the `assertion` parameter — with no browser redirect and no
Keycloak-issued secret ever touching the external party. It landed as a **preview** feature in
26.5 and was promoted to **fully supported** in 26.6; this chapter runs it unchanged on this
repo's pinned **RHBK 26.6**.

Together with **Token Exchange V2** (Chapter 06), this is Keycloak's recommended replacement for
the deprecated legacy V1 external-to-internal token exchange: Token Exchange V2 only re-audiences
a token a Keycloak client already holds, same-realm; JWT Authorization Grant is the half that
actually brings an **external** identity in — a token signed by an outside issuer, exchanged for a
Keycloak session, with the resulting user resolved via a real Keycloak account the external
identity is pre-linked to.

**The trust relationship is an Identity Provider, not a client setting.** The JWT's `iss` claim is
looked up against the realm's identity providers; whichever one matches is asked to validate the
assertion (signature, issuer, audience) and resolve a **brokered identity** — exactly the same
object Keycloak builds when brokering an interactive login — which is then looked up as a
**federated identity link** on an existing Keycloak user. There's no user auto-provisioning here:
the external `sub` must already be linked to a real account, or the grant fails outright.

## Which external issuer this chapter demos, and why

Reusing Chapter 05's **`external-issuer-demo`** realm as the stand-in external IdP, for the same
reason Chapter 05 picked it: a second realm in the same Keycloak instance is a completely separate
issuer (its own realm, keys, token endpoint), which is all this mechanism actually cares about —
nothing here is specific to Keycloak-as-the-external-issuer versus a real third-party OIDC
provider. Chapter 05's `external-issuer-demo` identity provider entry in `kc-features-demo` is
extended with this chapter's JWT Authorization Grant config, rather than adding a second identity
provider for the same issuer — Keycloak refuses two enabled providers sharing one issuer anyway.

## What's in the realm

**In `external-issuer-demo`** (`realm-exports/external-issuer-demo.json`):
- **`contractor`**: a real user (not a service account), with an explicit `id` in the realm export
  so the federated-identity link below can name it deterministically across a fresh
  `podman-compose down -v && up`.
- **`contractor-idp-client`**: a public, direct-grant-enabled client used only to mint `contractor`
  a real access token to use as the assertion. Its `access.token.lifespan` is set to **4 seconds**
  — short enough to demonstrate assertion expiry live within this walkthrough. It carries the same
  **audience mapper** pattern Chapter 05's workload clients use
  (`included.custom.audience: http://localhost:8080/realms/kc-features-demo`), and drops the
  built-in `roles` scope from `defaultClientScopes` for the same reason Chapter 05 did: that
  scope's audience-resolve mapper would otherwise add a second `account` audience, and Keycloak
  rejects an assertion with more than one.

**In `kc-features-demo`** (`realm-exports/kc-features-demo.json`):
- The existing **`external-issuer-demo`** identity provider gained three new `config` keys:
  `jwtAuthorizationGrantEnabled: "true"`, `jwtAuthorizationGrantAssertionReuseAllowed: "false"`
  (the default — a `jti` claim is required and tracked), and
  `jwtAuthorizationGrantMaxAllowedAssertionExpiration: "300"` (also the default — how long after
  issuance an otherwise-still-valid assertion remains acceptable).
- **`contractor`**: a new user, with a `federatedIdentities` entry naming `external-issuer-demo`
  as the provider and `contractor-idp-client`'s user id as the external `userId` — the link the
  grant resolves through. No `credentials` of her own: she never logs in to `kc-features-demo`
  directly.
- **`kc-jwt-grant-client`** (new, confidential — this grant requires client authentication even
  though RFC 7523 itself leaves it optional) carries the two client-side attributes this feature
  needs, both found in Keycloak's own `OIDCConfigAttributes` source rather than documented by
  literal key anywhere public-facing:
  - `oauth2.jwt.authorization.grant.enabled: "true"`
  - `oauth2.jwt.authorization.grant.idp: "external-issuer-demo"` — the **allow-list** of identity
    provider aliases this client may present assertions from (a client enabled for the grant still
    can't use an issuer it isn't explicitly allowed to).

## Setup

```
podman-compose up -d
```

## 1. Get contractor's access token from the EXTERNAL issuer

```bash
EXT_TOKEN=$(curl -s -X POST http://localhost:8080/realms/external-issuer-demo/protocol/openid-connect/token \
  -d client_id=contractor-idp-client \
  -d grant_type=password \
  -d username=contractor \
  -d password=contractor-password \
  | python3 -c "import sys,json; print(json.load(sys.stdin)['access_token'])")

echo "$EXT_TOKEN" | cut -d. -f2 | python3 -c "
import sys,base64,json
p = sys.stdin.read() + '=' * 3
print(json.dumps(json.loads(base64.urlsafe_b64decode(p)), indent=2))
"
```

**Expected result**: a decoded token with `"iss": "http://localhost:8080/realms/external-issuer-demo"`,
a single-value `"aud": "http://localhost:8080/realms/kc-features-demo"`, and
`"sub"` equal to `contractor`'s user id in `external-issuer-demo` — this is the externally-issued
assertion the grant below will trade in. This token is a real, normal access token; nothing about
minting it is specific to JWT Authorization Grant.

## 2. Exchange it for a kc-features-demo access token

```bash
curl -s -w "\nHTTP %{http_code}\n" -X POST http://localhost:8080/realms/kc-features-demo/protocol/openid-connect/token \
  -d client_id=kc-jwt-grant-client \
  -d client_secret=kc-jwt-grant-client-secret \
  -d grant_type=urn:ietf:params:oauth:grant-type:jwt-bearer \
  -d assertion="$EXT_TOKEN"
```

**Expected result**: `HTTP 200` with a fresh `kc-features-demo` access token — **no `refresh_token`
field at all** (RFC 7523 recommends never issuing one for this grant; Keycloak enforces it, and
also never persists a session for it — see below). Decode it and compare to the external token:
`sub` is now `contractor`'s **`kc-features-demo`** user id (not her external one), `azp` is
`kc-jwt-grant-client`, and `preferred_username`/`email` come from her real `kc-features-demo`
account — the grant resolved the external identity to that account via the federated-identity
link, not by copying claims off the assertion.

## 3. Rejected: replaying the exact same assertion a second time

```bash
curl -s -X POST http://localhost:8080/realms/kc-features-demo/protocol/openid-connect/token \
  -d client_id=kc-jwt-grant-client \
  -d client_secret=kc-jwt-grant-client-secret \
  -d grant_type=urn:ietf:params:oauth:grant-type:jwt-bearer \
  -d assertion="$EXT_TOKEN" \
  -w "\nHTTP %{http_code}\n"
```

**Expected result**: `{"error":"invalid_grant","error_description":"Token reuse detected"}`,
`HTTP 400` — Keycloak tracks each assertion's `jti` per issuer and refuses a second use, since
`jwtAuthorizationGrantAssertionReuseAllowed` is `false`.

## 4. Rejected: a tampered signature

```bash
EXT_TOKEN2=$(curl -s -X POST http://localhost:8080/realms/external-issuer-demo/protocol/openid-connect/token \
  -d client_id=contractor-idp-client -d grant_type=password \
  -d username=contractor -d password=contractor-password \
  | python3 -c "import sys,json; print(json.load(sys.stdin)['access_token'])")

TAMPERED="${EXT_TOKEN2%??}XX"

curl -s -X POST http://localhost:8080/realms/kc-features-demo/protocol/openid-connect/token \
  -d client_id=kc-jwt-grant-client \
  -d client_secret=kc-jwt-grant-client-secret \
  -d grant_type=urn:ietf:params:oauth:grant-type:jwt-bearer \
  -d assertion="$TAMPERED" \
  -w "\nHTTP %{http_code}\n"
```

**Expected result**: `{"error":"invalid_grant","error_description":"Invalid signature"}`,
`HTTP 400` — the assertion is verified against `external-issuer-demo`'s JWKS exactly like any
other OIDC-issued token.

## 5. Rejected: an expired assertion

```bash
EXT_TOKEN3=$(curl -s -X POST http://localhost:8080/realms/external-issuer-demo/protocol/openid-connect/token \
  -d client_id=contractor-idp-client -d grant_type=password \
  -d username=contractor -d password=contractor-password \
  | python3 -c "import sys,json; print(json.load(sys.stdin)['access_token'])")

sleep 6  # contractor-idp-client's access tokens live only 4 seconds

curl -s -X POST http://localhost:8080/realms/kc-features-demo/protocol/openid-connect/token \
  -d client_id=kc-jwt-grant-client \
  -d client_secret=kc-jwt-grant-client-secret \
  -d grant_type=urn:ietf:params:oauth:grant-type:jwt-bearer \
  -d assertion="$EXT_TOKEN3" \
  -w "\nHTTP %{http_code}\n"
```

**Expected result**: `{"error":"invalid_grant","error_description":"Token is not active"}`,
`HTTP 400` — the assertion's own `exp` claim has passed.

## 6. Rejected: a token from an identity the issuer vouches for, but that isn't linked to any account

```bash
WORKLOAD_A_TOKEN=$(curl -s -X POST http://localhost:8080/realms/external-issuer-demo/protocol/openid-connect/token \
  -d client_id=workload-a -d client_secret=workload-a-secret -d grant_type=client_credentials \
  | python3 -c "import sys,json; print(json.load(sys.stdin)['access_token'])")

curl -s -X POST http://localhost:8080/realms/kc-features-demo/protocol/openid-connect/token \
  -d client_id=kc-jwt-grant-client \
  -d client_secret=kc-jwt-grant-client-secret \
  -d grant_type=urn:ietf:params:oauth:grant-type:jwt-bearer \
  -d assertion="$WORKLOAD_A_TOKEN" \
  -w "\nHTTP %{http_code}\n"
```

**Expected result**: `{"error":"invalid_grant","error_description":"User not found"}`,
`HTTP 400` — `workload-a`'s token (reused from Chapter 05: same issuer, already trusted and
signature-valid) carries `sub: "workload-a"`, which has no `federatedIdentities` entry on any
`kc-features-demo` user. A validly-signed, correctly-audienced, unexpired assertion from a fully
trusted issuer is still rejected if the external identity it names was never linked to an account
— the grant is strictly opt-in per user, not "anything this issuer signs logs someone in."

## Cleanup

```
podman-compose down
```

## Gotchas

1. **The two client attributes aren't documented by their literal JSON key anywhere user-facing**
   — the Admin Console just shows "JWT Authorization Grant" and "Allowed Identity Providers for
   JWT Authorization Grant" toggles/pickers. The actual keys,
   `oauth2.jwt.authorization.grant.enabled` and `oauth2.jwt.authorization.grant.idp`, come from
   Keycloak's own `OIDCConfigAttributes` source (confusingly, the *identity provider's* matching
   config key is just `jwtAuthorizationGrantEnabled`, no `oauth2.` prefix, no dots — client and
   IdP config use unrelated naming conventions for what looks like the same switch).
2. **A client enabled for the grant still needs the issuing identity provider on its own
   allow-list** (`oauth2.jwt.authorization.grant.idp`) — enabling the grant alone isn't enough;
   this chapter's realm config hit `"Identity Provider is not allowed for the client"` until that
   attribute was added.
3. **Reusing Chapter 05's identity provider, not adding a second one, is load-bearing**: Keycloak
   refuses to save two *enabled* identity providers that share an `issuer`, specifically so this
   grant's issuer-to-provider lookup stays unambiguous.
4. **This grant never creates a persisted session** — `"refresh_expires_in":0` and no
   `refresh_token` in the response aren't a configuration choice, they're how the grant always
   behaves; each call authenticates fresh against the external assertion.
5. **The external access token's own `expires_in` governs assertion expiry**, not some separate
   "assertion lifetime" you set when building it — `jwtAuthorizationGrantMaxAllowedAssertionExpiration`
   only caps how long *after issuance* an otherwise-still-valid assertion remains acceptable
   (default 300s, well above a normal token's own `exp`), so in practice the assertion's own `exp`
   claim (steps 1 and 5 above) is what actually runs out first.
