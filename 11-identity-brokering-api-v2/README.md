# Chapter 11: Identity Brokering API v2

When Keycloak brokers a login to an external identity provider, it can store the token that
external IdP returned so an application can later retrieve it — to call the external provider's
own APIs, or to pull extra claims a one-time login didn't carry. **Identity Brokering API V2**
(`identity-brokering-api:v2`) is a rewrite of that retrieval endpoint: V1 hands the external token
to whichever user holds a `read-token` client role, over `GET`, no client authentication at all;
V2 moves the authorization decision onto the **client** instead (confidential clients only, each
explicitly enabled per IdP alias), switches to `POST` with real client authentication, and returns
an OAuth-2.0-shaped JSON response (`access_token` / `error`). It also adds a **"Store token in
session"** option that keeps the external token in the user session (fast path) instead of only
the database (V1's only option, still available in V2 as a fallback).

V2 landed as **preview** in 26.6 and was promoted to **supported** (still **disabled by default**)
in 26.7; this chapter runs it on this repo's pinned **RHBK 26.6**, where the capability is already
present — it just needs the feature flag turned on:

```
podman-compose -f ../podman-compose.yml -f podman-compose.idp-v2.yml up -d
```

(`podman-compose.idp-v2.yml` only adds `--features=identity-brokering-api:v2` to the start
command — no image change, unlike the community-Keycloak fallback chapters, since RHBK 26.6
already ships the preview feature.)

## Why this chapter needs a *real* brokered login, unlike Chapters 05 and 07

Chapters 05 and 07 both reuse `external-issuer-demo` (a second realm standing in for an external
IdP) purely as a **trust anchor** — Keycloak validates a signed external token against that
realm's issuer/JWKS, but no actual browser redirect into that realm, and no authorization-code
exchange with it, ever happens. The `external-issuer-demo` identity provider entry those chapters
added even says so: its `clientId`/`clientSecret` were a placeholder, "unused — not a real OAuth
login."

This chapter is the first to actually need that login to happen for real — only a genuine
brokered login creates an external token worth storing and retrieving. So it **replaces that
placeholder with a real client** (`kc-broker-client`, new in `external-issuer-demo`) that
Keycloak authenticates as when it exchanges the authorization code at the external token
endpoint, and drives one actual authorization-code login through it.

## What's in the realms

**In `external-issuer-demo`** (`realm-exports/external-issuer-demo.json`):
- **`kc-broker-client`**: a new confidential, standard-flow client — unlike Chapters 05/07's
  clients (`workload-a`/`workload-b`, service-account only; `contractor-idp-client`, Direct Grant
  only), this one has a real redirect URI
  (`http://localhost:8080/realms/kc-features-demo/broker/external-issuer-demo/endpoint`, Keycloak's
  own broker callback) and is what `kc-features-demo`'s identity provider entry now uses as its
  own OAuth client on this realm.
- `contractor` (added in Chapter 07, reused unchanged): the real user who logs in through the
  broker below. She's already linked via `federatedIdentities` to a `kc-features-demo` user, so
  this chapter's login auto-completes with no "review profile" interstitial.

**In `kc-features-demo`** (`realm-exports/kc-features-demo.json`):
- The existing `external-issuer-demo` identity provider (from Chapter 05) is **extended, not
  duplicated** — same reason as Chapter 07: Keycloak refuses two enabled identity providers
  sharing one issuer. Its `clientId`/`clientSecret` now point at the real `kc-broker-client`
  above (previously the inert placeholder), and it gains `"storeTokenInSession": "true"` — the V2
  option that keeps the external token in the user session, read fast on retrieval, with the
  database only a fallback.
- **`kc-broker-login-client`**: a new public, standard-flow client dedicated to driving the
  browser login below, kept separate from `kc-basics-client` so Chapter 02's
  `minimum.acr.value: "silver"` (enforced on every `kc-basics-client` login) doesn't interact with
  a brokered login path that never goes through the `forms` subflow at all. It carries an audience
  mapper naming `kc-broker-token-client` (see Gotchas) and, because the realm's `browser-step-up`
  flow already has `identity-provider-redirector` wired in as an `ALTERNATIVE` (from Chapter 02),
  needs nothing else to show the external IdP as a login option.
- **`kc-broker-token-client`**: a new confidential client — the one that actually calls the V2
  retrieval endpoint. It's a separate client from the one the user logs in with, on purpose: V2
  authorizes the *retrieving* client, not the user, so any confidential client explicitly enabled
  for an IdP can fetch the token, regardless of which client issued the bearer token it presents.
  Two attributes, undocumented by their literal key anywhere user-facing (found in Keycloak's own
  `OIDCConfigAttributes` source, same pattern as Chapter 07's grant attributes):
  - `external.token.enabled: "true"` — **Allow retrieve external tokens** in the admin console.
  - `external.token.idp: "external-issuer-demo"` — **Allowed Identity Providers for External
    Tokens**, the allow-list (`##`-delimited if more than one alias).

## Setup

```
podman-compose -f ../podman-compose.yml -f podman-compose.idp-v2.yml up -d
cd 11-identity-brokering-api-v2
BASE=http://localhost:8080
```

## 1. Drive a real brokered login through the external IdP

Unlike Chapter 02's single-realm step-up flow, this authorization code round-trips through
**two** realms: `kc-features-demo`'s login page, then `external-issuer-demo`'s, then back. A
cookie jar carries both realms' session cookies (they're path-scoped per realm, so one jar is
fine), and PKCE protects `kc-broker-login-client`'s public-client authorization code.

```bash
rm -f cj.txt
CODE_VERIFIER=$(python3 -c "import secrets,base64; print(base64.urlsafe_b64encode(secrets.token_bytes(32)).decode().rstrip('='))")
CODE_CHALLENGE=$(python3 -c "
import hashlib, base64
v = '$CODE_VERIFIER'
print(base64.urlsafe_b64encode(hashlib.sha256(v.encode()).digest()).decode().rstrip('='))
")

# a. GET the authorization endpoint for the dedicated broker-login client
curl -s -c cj.txt -o login_page.html \
  "$BASE/realms/kc-features-demo/protocol/openid-connect/auth?client_id=kc-broker-login-client&response_type=code&scope=openid&redirect_uri=http://localhost:4002/callback&code_challenge=$CODE_CHALLENGE&code_challenge_method=S256&state=xyz"

# b. Follow the "external-issuer-demo" IdP button the Identity Provider Redirector renders
IDP_LINK=$(grep -o 'href="[^"]*external-issuer-demo[^"]*"' login_page.html | head -1 | sed 's/href="//;s/"$//;s/&amp;/\&/g')
curl -s -b cj.txt -c cj.txt -L -o external_login_page.html "$BASE$IDP_LINK"

# c. POST contractor's credentials to external-issuer-demo's own login form
FORM_ACTION=$(grep -o '<form[^>]*action="[^"]*"' external_login_page.html | sed 's/.*action="//;s/"$//;s/&amp;/\&/g')
curl -s -b cj.txt -c cj.txt -D headers1.txt -o /dev/null -X POST "$FORM_ACTION" \
  --data-urlencode "username=contractor" --data-urlencode "password=contractor-password"

# d. Follow the redirect back into kc-features-demo's broker callback (completes the brokered login)
LOC1=$(grep -i '^location' headers1.txt | sed 's/^[Ll]ocation: //' | tr -d '\r')
curl -s -b cj.txt -c cj.txt -D headers2.txt -o /dev/null "$LOC1"

# e. Pull the authorization code off the final redirect to kc-broker-login-client's redirect_uri
LOC2=$(grep -i '^location' headers2.txt | sed 's/^[Ll]ocation: //' | tr -d '\r')
CODE=$(python3 -c "
import urllib.parse as u, sys
print(u.parse_qs(u.urlparse(sys.argv[1]).query)['code'][0])
" "$LOC2")

# f. Exchange it for a kc-features-demo token
TOKEN_RESP=$(curl -s -X POST "$BASE/realms/kc-features-demo/protocol/openid-connect/token" \
  -d grant_type=authorization_code -d client_id=kc-broker-login-client \
  -d redirect_uri=http://localhost:4002/callback -d code="$CODE" -d code_verifier="$CODE_VERIFIER")
ACCESS_TOKEN=$(echo "$TOKEN_RESP" | python3 -c "import sys,json; print(json.load(sys.stdin)['access_token'])")

echo "$ACCESS_TOKEN" | cut -d. -f2 | python3 -c "
import sys, base64, json
p = sys.stdin.read(); p += '=' * (-len(p) % 4)
print(json.dumps(json.loads(base64.urlsafe_b64decode(p)), indent=2))
"
```

**Expected result**: step (d)'s redirect lands straight on `kc-broker-login-client`'s
`redirect_uri` with an authorization code — no "review profile" page, because `contractor` is
already linked. The decoded access token shows `"iss": ".../realms/kc-features-demo"`,
`"preferred_username": "contractor"`, and `"aud": ["kc-broker-token-client", "account"]` (see
Gotchas for why `kc-broker-token-client` is there). This is an ordinary `kc-features-demo` token;
nothing about it is V2-specific yet — V2 only changes what happens next.

## 2. Retrieve the stored external token via the V2 endpoint

```bash
curl -s -X POST "$BASE/realms/kc-features-demo/broker/external-issuer-demo/token" \
  -d client_id=kc-broker-token-client \
  -d client_secret=kc-broker-token-client-secret \
  -d token="$ACCESS_TOKEN" | python3 -m json.tool
```

**Expected result**: a `200` JSON response with its own `access_token` — decode it and it's
visibly a **different, separately-issued** token:

```bash
EXT_ACCESS_TOKEN=$(curl -s -X POST "$BASE/realms/kc-features-demo/broker/external-issuer-demo/token" \
  -d client_id=kc-broker-token-client -d client_secret=kc-broker-token-client-secret -d token="$ACCESS_TOKEN" \
  | python3 -c "import sys,json; print(json.load(sys.stdin)['access_token'])")

echo "$EXT_ACCESS_TOKEN" | cut -d. -f2 | python3 -c "
import sys, base64, json
p = sys.stdin.read(); p += '=' * (-len(p) % 4)
print(json.dumps(json.loads(base64.urlsafe_b64decode(p)), indent=2))
"
```

`"iss": ".../realms/external-issuer-demo"`, `"azp": "kc-broker-client"`, `"sub"` equal to
`contractor`'s **external-issuer-demo** user id — this is the token `external-issuer-demo` issued
to `kc-broker-client` during step 1's authorization-code exchange, read back out of
`contractor`'s `kc-features-demo` user session (not fetched fresh — `storeTokenInSession`
captured it at login time).

## 3. Rejected: a public client can't retrieve tokens at all

```bash
curl -s -X POST "$BASE/realms/kc-features-demo/broker/external-issuer-demo/token" \
  -d client_id=kc-broker-login-client -d token="$ACCESS_TOKEN"
```

**Expected result**: `{"error":"invalid_client","error_description":"public clients not allowed"}`
— V2's first check rejects any public client outright, before even looking at its external-token
configuration. (V1 has no such restriction; any client whose user held `read-token` could do this
over `GET`.)

## 4. Rejected: a confidential client that isn't enabled for this IdP

```bash
curl -s -X POST "$BASE/realms/kc-features-demo/broker/external-issuer-demo/token" \
  -d client_id=kc-token-exchange-client -d client_secret=kc-token-exchange-client-secret -d token="$ACCESS_TOKEN"
```

**Expected result**: `{"error":"invalid_client","error_description":"Client not allowed to retrieve token for the provider"}`
— `kc-token-exchange-client` (Chapter 06) is confidential, but never set `external.token.enabled`
or named `external-issuer-demo` on its allow-list. The same error (and the same check) also fires
for `kc-broker-token-client` itself against any IdP alias *not* on its own allow-list, including
one that doesn't exist.

## Cleanup

```
podman-compose -f ../podman-compose.yml -f podman-compose.idp-v2.yml down
```

## Gotchas

1. **The retrieving client must be in the presented token's audience.** `IdentityBrokerService`
   checks `client.getClientId().equals(token.getIssuedFor()) || token.hasAudience(client.getClientId())`
   before anything else IdP-specific — reject it and you get a generic
   `{"error":"unauthorized_client","error_description":"Client is not within the token audience"}`
   that has nothing to do with brokering configuration at all. Since `kc-broker-token-client` is
   deliberately a *different* client from the one that logged the user in
   (`kc-broker-login-client`, `azp` on the token), it needs its own audience mapper on
   `kc-broker-login-client` — the same "exchange target needs a self-pointing audience mapper"
   gotcha Chapter 06 hit with Standard Token Exchange V2, for an unrelated reason here (audience
   presence, not scope narrowing).
2. **The IdP's `clientId`/`clientSecret` are Keycloak's *own* OAuth client on the external realm**,
   not a `kc-features-demo` client — easy to get backwards, since Chapters 05/07's identical-looking
   `clientId: "kc-federated-client"` value was actually a decoy naming a `kc-features-demo` client
   that happens to share a name, never resolved on the external side because no real login ever
   used it.
3. **A client-level attribute description over ~240 characters breaks realm import outright**:
   Keycloak's `CLIENT.DESCRIPTION` database column is `VARCHAR(255)`, and `--import-realm` fails
   the whole import with a raw Liquibase/SQL error (`Value too long for column`), not a validation
   message pointing at the field — found the hard way while drafting `kc-broker-client`'s
   description.
4. **V2 is additive, not a replacement switch** — enabling `identity-brokering-api:v2` doesn't
   disable V1 (`IDENTITY_BROKERING_API_V1` stays `Type.DEFAULT`, i.e. on, unless a deployment
   explicitly disables it); both the `GET .../token` (V1) and `POST .../token` (V2) routes answer
   on the same path, differing only by HTTP method. RHBK's own roadmap has V1 deprecated and
   eventually removed, replaced by V2 as the default — this repo demos V2 without turning V1 off.
