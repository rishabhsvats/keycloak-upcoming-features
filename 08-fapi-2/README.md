# Chapter 08: FAPI 2.0

**FAPI 2.0** (the Financial-grade API Security Profile) is Keycloak's name for conforming a
client to the [FAPI 2.0 Security Profile (Final)](https://openid.net/specs/fapi-security-profile-2_0-final.html)
and related specs — a stricter, standardized bundle of OAuth2/OIDC client requirements (PAR, PKCE,
strong client authentication, DPoP or mTLS token binding, no implicit grant, and more) aimed at
high-assurance use cases like open banking. Keycloak doesn't implement FAPI as a single toggle;
it ships it as a **client policy** that bundles a dozen individually-meaningful requirements
("executors") behind one name, so enabling it means wiring a policy to a profile, not setting one
flag. Draft client profiles for this landed in 26.0 and were finalized to full spec compliance in
26.4 — already true of this repo's pinned RHBK 26.6, no version fallback needed for this chapter.

## Which FAPI 2.0 variant, and why

Keycloak ships **four** built-in global client profiles for FAPI 2.0, automatically available in
every realm without needing to define them — they only differ in the executors for message
signing and token binding:

| Profile | Message signing (request objects) | Token binding |
|---|---|---|
| `fapi-2-security-profile` | no | **mTLS** (`holder-of-key-enforcer`) |
| `fapi-2-message-signing` | yes (`secure-request-object`) | **mTLS** |
| `fapi-2-dpop-security-profile` | no | **DPoP** (`dpop-bind-enforcer`) |
| `fapi-2-dpop-message-signing` | yes | **DPoP** |

This chapter uses **`fapi-2-dpop-security-profile`**: the mTLS variants' `holder-of-key-enforcer`
executor requires every token request to present a client TLS certificate, which means standing
up a separate mutual-TLS listener in front of Keycloak — out of scope for a `podman-compose`
walkthrough. DPoP-bound tokens need no extra infrastructure (just a signed proof JWT per request,
the same mechanism Chapter 04 built), and the DPoP variant enforces everything else a FAPI 2.0
client needs regardless of binding mechanism: PAR, PKCE, private_key_jwt client authentication,
an approved signature algorithm, consent, and no implicit grant.

`fapi-2-dpop-security-profile`'s executors, and what each one actually checks:

| Executor | What it enforces |
|---|---|
| `confidential-client` | the client cannot be public |
| `secure-client-authenticator` | `clientAuthenticatorType` must be `client-jwt` or `client-x509` (no client secret) |
| `secure-client-uris` | every client URI (redirect URI included) must be `https://` with no wildcards |
| `secure-signature-algorithm` | defaults `id_token`/`access_token`/request-object/token-endpoint-auth signing to `PS256` |
| `secure-signature-algorithm-signed-jwt` | the `client_assertion`'s own JWS header `alg` must be PS256/PS384/PS512/ES256/ES384/ES512 |
| `consent-required` | user consent is required |
| `full-scope-disabled` | no implicit full realm-role scope |
| `reject-implicit-grant` | `response_type=token`/`id_token` is rejected |
| `pkce-enforcer` | PKCE with `S256` is mandatory |
| `secure-client-authentication-assertion` | the `client_assertion`'s `aud` must be exactly the realm issuer URL |
| `secure-par-content` | the authorization request **must** arrive via a Pushed Authorization Request |
| `dpop-bind-enforcer` | access tokens must be DPoP-bound (`dpop.bound.access.tokens`) |

These facts come straight from Keycloak's own
`services/src/main/resources/keycloak-default-client-profiles.json` and the executor classes in
`org.keycloak.services.clientpolicy.executor` — none of this is in the public admin guide at this
level of detail.

## What's in the realm

- **`kc-fapi2-client`** (new, confidential): `clientAuthenticatorType: "client-jwt"` (private_key_jwt,
  no client secret — `use.jwks.string`/`jwks.string` register its own fixed EC P-256 public key
  inline, `kid: fapi2-demo-key`), `dpop.bound.access.tokens: "true"`,
  `pkce.code.challenge.method: "S256"`, `token.endpoint.auth.signing.alg: "ES256"` (the algorithm
  its client assertions must use), `id.token.signed.response.alg`/`access.token.signed.response.alg:
  "PS256"`, `consentRequired: true`, `fullScopeAllowed: false`, `implicitFlowEnabled: false`, and a
  single `redirectUris` entry that's deliberately `https://` (`secure-client-uris` rejects anything
  else) even though nothing is actually listening there — this walkthrough only ever reads the
  `Location` header after login, never follows the redirect.
- **A client role, not a client scope, picks out which clients the policy applies to**:
  `kc-fapi2-client` carries a marker client role `fapi2-profile`, and the policy's condition is
  `client-roles: ["fapi2-profile"]`. Earlier chapters discovered that adding a top-level
  `clientScopes` array to this realm's export suppresses Keycloak's own built-in scope
  auto-creation (Chapter 01's gotcha) — client-scope-based policy conditions need exactly that kind
  of custom scope, so this chapter sidesteps the whole class of bug by conditioning on a
  **client role** instead, which lives entirely under `roles.client.kc-fapi2-client` and touches
  nothing realm-wide.
- **`clientPolicies`** (realm-level, top-level JSON key — not nested under `attributes`, unlike
  most other per-feature realm config in this repo): one policy,
  `fapi-2-dpop-security-profile-policy`, condition `client-roles` matching `fapi2-profile`, profile
  `fapi-2-dpop-security-profile`. The profile itself needs no definition in the realm export — all
  four FAPI 2.0 profiles are global and built into the server.

## Setup

```
podman-compose up -d
cd 08-fapi-2
```

The client's signing key is a fixed EC P-256 keypair (`fapi2-client-key.pem`, public JWK baked
into the realm export) so the walkthrough is deterministic. Two small Node scripts (no npm
dependencies) do the signing on demand: `make-client-assertion.mjs` builds the `private_key_jwt`
client assertion, and `make-dpop-proof.mjs` (copied from Chapter 04) builds the DPoP proof. Every
command below is meant to be run in order, in the same shell session — later steps reuse variables
set by earlier ones.

## 1. Build a PKCE pair and a client assertion, then push the authorization request via PAR

```bash
BASE=http://localhost:8080/realms/kc-features-demo

CODE_VERIFIER="abcdefghij0123456789ABCDEFGHIJ0123456789abc"
CODE_CHALLENGE=$(printf '%s' "$CODE_VERIFIER" | openssl dgst -binary -sha256 | openssl base64 -A | tr '+/' '-_' | tr -d '=')
CLIENT_ASSERTION=$(node make-client-assertion.mjs fapi2-client-key.pem "$BASE")

# A client_assertion's jti is single-use (replay protection) -- so the PAR
# call is only made once, and both the printed response and REQUEST_URI below
# come from this same $PAR_RESP, not a second call reusing $CLIENT_ASSERTION.
PAR_RESP=$(curl -s -X POST "$BASE/protocol/openid-connect/ext/par/request" \
  -d client_id=kc-fapi2-client \
  --data-urlencode "client_assertion_type=urn:ietf:params:oauth:client-assertion-type:jwt-bearer" \
  --data-urlencode "client_assertion=$CLIENT_ASSERTION" \
  -d response_type=code \
  --data-urlencode "redirect_uri=https://fapi2-demo.local/callback" \
  -d scope=openid \
  -d code_challenge="$CODE_CHALLENGE" -d code_challenge_method=S256)
echo "$PAR_RESP"
```

**Expected result**: `{"request_uri":"urn:ietf:params:oauth:request_uri:...","expires_in":60}`.
No login has happened yet — this just registers the request's parameters (client assertion
included) server-side and hands back a one-time reference to them. Extract it:

```bash
REQUEST_URI=$(echo "$PAR_RESP" | python3 -c "import sys,json; print(json.load(sys.stdin)['request_uri'])")
REQUEST_URI_ENC=$(python3 -c "import urllib.parse,sys; print(urllib.parse.quote(sys.argv[1]))" "$REQUEST_URI")
```

## 2. GET the authorization endpoint with only `client_id` + `request_uri`, and log in as bob

```bash
JAR=$(mktemp)
curl -s -L -c "$JAR" -b "$JAR" -o /tmp/login.html \
  "$BASE/protocol/openid-connect/auth?client_id=kc-fapi2-client&request_uri=$REQUEST_URI_ENC"
FORM_ACTION=$(grep -o 'action="[^"]*"' /tmp/login.html | head -1 | sed 's/action="//;s/"$//' | sed 's/\&amp;/\&/g')

curl -s --max-redirs 0 -c "$JAR" -b "$JAR" -D - -o /dev/null \
  --data-urlencode "username=bob" --data-urlencode "password=bob-password" --data-urlencode "login=Sign In" \
  "$FORM_ACTION"
```

**Expected result** (first login for bob only — `consentRequired: true` on this client):

```
Location: http://localhost:8080/realms/kc-features-demo/login-actions/required-action?execution=OAUTH_GRANT&...
```

None of the authorization request's parameters were ever sent to `/auth` directly — only
`client_id` and the opaque `request_uri`, exactly what `secure-par-content` requires. If bob had
already consented on a previous run of this walkthrough, this `Location` header would instead be
the final redirect from step 3 below, and step 3 could be skipped entirely.

## 3. Accept the consent screen and extract the authorization code

```bash
curl -s -L -c "$JAR" -b "$JAR" -o /tmp/consent.html \
  "http://localhost:8080/realms/kc-features-demo/login-actions/required-action?execution=OAUTH_GRANT&client_id=kc-fapi2-client&tab_id=$(grep -oP 'tab_id=\K[^&"]+' /tmp/login.html | head -1)&client_data=$(grep -oP 'client_data=\K[^&"]+' /tmp/login.html | head -1)"
CONSENT_ACTION=$(grep -o 'action="[^"]*"' /tmp/consent.html | head -1 | sed 's/action="//;s/"$//' | sed 's/\&amp;/\&/g')

CODE=$(curl -s --max-redirs 0 -c "$JAR" -b "$JAR" -D - -o /dev/null \
  --data-urlencode "accept=Yes" "http://localhost:8080${CONSENT_ACTION}" \
  | grep -i "^location" | python3 -c "
import sys, urllib.parse
loc = sys.stdin.read().split(': ', 1)[1]
print(urllib.parse.parse_qs(urllib.parse.urlparse(loc).query)['code'][0])
")
rm -f "$JAR"
echo "CODE=$CODE"
```

**Expected result**: a `code` value, e.g.
`eb5aa724-0104-ffa1-6b8c-9ef20ecdf8a6.ClmtUkQ44naeMhCk-iEMke3i.5f47d10c-815d-4c37-a43c-72975124b82a`.
`https://fapi2-demo.local/callback` was never actually resolved — the `Location` header was read
straight off the response, the same way a real browser-based client would read it off its own
redirect without a human needing to follow it by hand.

## 4. Exchange the code for a DPoP-bound token set

```bash
CLIENT_ASSERTION2=$(node make-client-assertion.mjs fapi2-client-key.pem "$BASE")
DPOP_PROOF=$(node make-dpop-proof.mjs /tmp/fapi2-dpop-key.json POST "$BASE/protocol/openid-connect/token")

TOKEN_RESP=$(curl -s -X POST "$BASE/protocol/openid-connect/token" \
  -H "DPoP: $DPOP_PROOF" \
  -d grant_type=authorization_code -d client_id=kc-fapi2-client -d code="$CODE" \
  --data-urlencode "redirect_uri=https://fapi2-demo.local/callback" -d code_verifier="$CODE_VERIFIER" \
  --data-urlencode "client_assertion_type=urn:ietf:params:oauth:client-assertion-type:jwt-bearer" \
  --data-urlencode "client_assertion=$CLIENT_ASSERTION2")

ACCESS_TOKEN=$(echo "$TOKEN_RESP" | python3 -c "import sys,json; print(json.load(sys.stdin)['access_token'])")
echo "$TOKEN_RESP" | python3 -m json.tool
echo "$ACCESS_TOKEN" | cut -d. -f2 | python3 -c "
import sys,base64,json
p = sys.stdin.read() + '=' * 3
print(json.dumps(json.loads(base64.urlsafe_b64decode(p)), indent=2))
"
```

**Expected result**: `"token_type": "DPoP"`, and the decoded access token shows
`"cnf": {"jkt": "..."}` (the thumbprint of the key that signed the DPoP proof — proof the token is
bound to that key, not a bearer token anyone holding it could replay) plus `"azp": "kc-fapi2-client"`,
`"preferred_username": "bob"`. Decoding the token's own header
(`echo "$ACCESS_TOKEN" | cut -d. -f1 | ...`) shows `"alg": "PS256"` — Keycloak auto-applied the
FAPI-approved default signing algorithm, never asked for explicitly in this chapter's realm config.

Every requirement from the executor table above was exercised to get here: PAR (step 1), an https
redirect URI, private_key_jwt client authentication instead of a secret, PKCE's `code_verifier`,
consent (step 3), and DPoP binding (this step) — any one of them missing would have failed the
request, as the next three steps show.

## 5. Rejected: skipping PAR entirely

```bash
curl -s -G "$BASE/protocol/openid-connect/auth" \
  --data-urlencode "client_id=kc-fapi2-client" \
  --data-urlencode "response_type=code" \
  --data-urlencode "scope=openid" \
  --data-urlencode "redirect_uri=https://fapi2-demo.local/callback" \
  --data-urlencode "code_challenge=abc" --data-urlencode "code_challenge_method=S256" \
  | grep -o '<p class="instruction">[^<]*</p>'
```

**Expected result**: `<p class="instruction">request_uri not included.</p>` — `secure-par-content`
fires on the authorization endpoint itself, before login is even reached. A FAPI 2.0 client can't
fall back to the classic inline-query-parameter authorization request at all, even with every
other parameter present and otherwise valid.

## 6. Rejected: a client assertion signed with HS256 instead of an allowed asymmetric algorithm

```bash
CA_HS256=$(node make-client-assertion.mjs fapi2-client-key.pem "$BASE" --alg HS256)
curl -s -X POST "$BASE/protocol/openid-connect/token" \
  -d grant_type=client_credentials -d client_id=kc-fapi2-client \
  --data-urlencode "client_assertion_type=urn:ietf:params:oauth:client-assertion-type:jwt-bearer" \
  --data-urlencode "client_assertion=$CA_HS256"
```

**Expected result**: `{"error":"invalid_client","error_description":"Invalid signature algorithm"}`.
This is actually caught earlier than the FAPI-specific `secure-signature-algorithm-signed-jwt`
executor: `client-jwt`'s own validator already rejects an assertion whose `alg` doesn't match the
client's configured `token.endpoint.auth.signing.alg` (`ES256` here). Either way, a symmetric
algorithm never gets a chance to be the deciding factor — this client has no shared secret to HMAC
with in the first place.

## 7. Rejected: every other requirement met, but no DPoP proof header

```bash
CA3=$(node make-client-assertion.mjs fapi2-client-key.pem "$BASE")
curl -s -X POST "$BASE/protocol/openid-connect/token" \
  -d grant_type=authorization_code -d client_id=kc-fapi2-client -d code="irrelevant-dpop-checked-first" \
  --data-urlencode "redirect_uri=https://fapi2-demo.local/callback" -d code_verifier="$CODE_VERIFIER" \
  --data-urlencode "client_assertion_type=urn:ietf:params:oauth:client-assertion-type:jwt-bearer" \
  --data-urlencode "client_assertion=$CA3"
```

**Expected result**: `{"error":"invalid_request","error_description":"DPoP proof is missing"}` —
even with a (deliberately invalid, to show it's never reached) authorization code, a real PKCE
verifier, and a valid client assertion all present, the missing DPoP proof is caught first. DPoP
and PAR are both "front-loaded" checks that run before the server even looks at whether the grant
itself is otherwise valid, which is why this produces a crisp, specific error rather than a vaguer
`invalid_grant`.

## Cleanup

```
podman-compose down
```

## Gotchas

- **The condition that attaches a client policy to "just this client" can't always be
  `client-scopes`.** That's the obvious choice and what the admin console nudges you toward, but
  it means adding a dedicated client scope to the realm — and the moment a realm export defines
  *any* `clientScopes`, Keycloak stops auto-creating the built-in ones for every other client
  (the Chapter 01 bug). `client-roles` conditions on a role scoped to one client instead, with zero
  realm-wide blast radius.
- **`clientPolicies` is a top-level realm JSON key**, not an `attributes` entry — easy to miss
  since most other per-chapter realm config in this repo (ACR maps, DPoP, token exchange, JWT
  grant) lives under `attributes` or a client's own `attributes`.
- **A client assertion's `alg` is checked twice, for different reasons.** `client-jwt`'s own
  validator checks it against the client's configured `token.endpoint.auth.signing.alg` (if set) —
  that's what actually rejected the HS256 case above. The FAPI policy's
  `secure-signature-algorithm-signed-jwt` executor is a *second*, independent check against the
  fixed FAPI-approved algorithm set, and would still fire even for a client with no configured
  signing algorithm at all.
- **DPoP and PAR are both "front-loaded" checks** — the server validates them before it even looks
  at whether the authorization code or grant is otherwise valid, which is why rejection #6 above
  still produces a crisp "DPoP proof is missing" rather than some less specific `invalid_grant`.
