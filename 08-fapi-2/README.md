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
./fapi2-demo.sh
```

The client's signing key is a fixed EC P-256 keypair (`fapi2-client-key.pem`, public JWK baked
into the realm export) so the walkthrough is deterministic — `make-client-assertion.mjs` signs a
fresh `private_key_jwt` client assertion against it on demand, and `make-dpop-proof.mjs` (copied
from Chapter 04) signs the DPoP proof.

### Compliant path

```
=== 1. PAR: push the authorization request, get back a request_uri ===
{"request_uri":"urn:ietf:params:oauth:request_uri:...","expires_in":60}

=== 2. GET the authorization endpoint with only client_id + request_uri, log in as bob ===
>>> Consent screen shown (first login for bob) -- accepting
Authorization code obtained (redirect_uri was never actually resolved -- only its Location header was read).

=== 3. Exchange the code at the token endpoint: client_assertion + PKCE verifier + DPoP proof ===
token_type: DPoP
access_token alg (header): PS256
access_token cnf.jkt (DPoP-bound key thumbprint): AS0GBaBd5JgjzK5sWqSYxLYxxK4uqweBwX9HETYB7TE
access_token azp: kc-fapi2-client
```

Every requirement in the table above is exercised here at once: the authorization request only
carries `client_id` + `request_uri` (PAR), the code exchange authenticates with a signed
`client_assertion` instead of a secret (private_key_jwt), PKCE's `code_verifier` is checked,
`token_type: DPoP` and `cnf.jkt` show the access token is bound to the caller's key, and the
token's own header confirms `PS256` (Keycloak auto-applied the FAPI-approved default signing
algorithm).

### Non-compliant requests, and why each is rejected

```
=== 4. Rejected: skipping PAR -- hitting /auth with the request inline instead of a request_uri ===
<p class="instruction">request_uri not included.</p>

=== 5. Rejected: client_assertion signed with HS256 instead of an allowed asymmetric algorithm ===
{"error":"invalid_client","error_description":"Invalid signature algorithm"}

=== 6. Rejected: a token request with every other requirement met, but no DPoP proof header ===
{"error":"invalid_request","error_description":"DPoP proof is missing"}
```

- **#4** is `secure-par-content` firing on the authorization endpoint itself: a FAPI 2.0 client
  can't fall back to the classic inline-query-parameter authorization request at all, even with
  every other parameter present and valid.
- **#5** happens before the request even reaches the FAPI-specific `secure-signature-algorithm-signed-jwt`
  executor — `client-jwt`'s own JWT validator already rejects a `client_assertion` whose `alg`
  doesn't match the client's configured `token.endpoint.auth.signing.alg` (`ES256` here). Either
  way, a symmetric algorithm never gets a chance to be the deciding factor: this client has no
  secret to HMAC with in the first place.
- **#6** shows the DPoP requirement is independent of everything else: a request can carry a
  perfectly valid PAR-derived code, PKCE verifier, and client assertion, and still be rejected
  outright for missing proof-of-possession.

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
