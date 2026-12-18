# Chapter 05: Federated client authentication

**Federated client authentication** lets a client authenticate to Keycloak's token endpoint
using a signed JWT issued by an *external* identity provider — a SPIFFE JWT-SVID, a Kubernetes
service account token, or a generic external OIDC provider's access token — instead of a static
client secret. The client never holds a Keycloak-issued secret at all: it fetches a short-lived
token from whatever already vouches for its identity (a workload identity platform, a cluster, a
third-party IdP) and hands that token straight to Keycloak as its `client_assertion`.

This landed as a **preview** feature (`client-auth-federated:v1`, client authenticator
`federated-jwt`). It is not in RHBK 26.6 at all — it's new enough that it's still preview even in
upstream community Keycloak. This chapter therefore uses **community Keycloak 26.8.2** with the
feature explicitly enabled, the same fallback pattern Chapter 02's SAML step-up section used:

```
podman-compose -f ../podman-compose.yml -f podman-compose.federated.yml up -d
```

(`podman-compose.federated.yml` overrides the image to `quay.io/keycloak/keycloak:26.8.2` and the
command to `start-dev --import-realm --features=client-auth-federated`.)

## Which federation method this chapter demos, and why

Of the three supported external-IdP types (OpenID Connect, SPIFFE, Kubernetes service accounts),
this chapter uses **generic external OIDC**, for one practical reason: SPIFFE needs a running
SPIFFE Workload API/trust domain, and Kubernetes needs a real cluster whose API server exposes a
service-account-token OIDC issuer — neither is available on this repo's local-only base stack.
An OIDC identity provider, on the other hand, is just a realm Keycloak can broker against, and
Keycloak itself can play that realm. So this chapter stands up a **second realm in the same
Keycloak instance**, `external-issuer-demo`, as the stand-in "external IdP" — it's a completely
separate issuer (its own realm, keys, and token endpoint) from `kc-features-demo`, which is what
actually matters for proving the mechanism: nothing here is specific to Keycloak-as-the-external-
issuer vs. a real third-party OIDC provider, Okta, Entra ID, or SPIFFE's own OIDC Discovery
Provider — they all come down to the same three claims (`iss`, `sub`, `aud`) validated the same
way.

## What's in the realm

**A new realm, `external-issuer-demo`** (`realm-exports/external-issuer-demo.json`), playing the
external identity provider:
- **`workload-a`**: a confidential, service-account-only client — the "trusted" external
  workload. Its client-credentials access tokens are what gets handed to `kc-features-demo` as a
  `client_assertion`.
- **`workload-b`**: a second service-account client in the *same* realm, used only for the
  rejection demo below — proves federated client auth trusts one specific external subject, not
  "anything this issuer signs."
- Both clients carry two protocol mappers:
  - an **audience mapper** (`oidc-audience-mapper`) hardcoding `aud` to
    `http://localhost:8080/realms/kc-features-demo` — required because `aud` must identify the
    *relying* realm (Keycloak's own validator rejects a token with more than one audience value,
    so `defaultClientScopes` on both clients also drops the built-in `roles` scope, whose
    `oidc-audience-resolve-mapper` would otherwise add a second `account` audience).
  - a **hardcoded-claim mapper** fixing `sub` to a stable string (`workload-a` / `workload-b`)
    instead of Keycloak's normal random per-import service-account user UUID — needed so the
    chapter's realm-export `jwt.credential.sub` value (below) stays correct across a fresh
    `podman-compose down -v && up`.

**In `kc-features-demo`** (`realm-exports/kc-features-demo.json`):
- **`identityProviders`**: one new OIDC identity provider, alias `external-issuer-demo`,
  `providerId: "oidc"`, pointing at `external-issuer-demo`'s issuer/authorization/token/JWKS
  endpoints. The one non-obvious attribute: **`config.supportsClientAssertions: "true"`** — the
  literal `OIDCIdentityProviderConfig.SUPPORTS_CLIENT_ASSERTIONS` key Keycloak's own
  `FederatedJWTClientAuthenticator`/`DefaultClientAssertionStrategy` source checks before it will
  even consider an identity provider as a trust anchor for client authentication. Without it, a
  perfectly valid assertion is silently rejected (`invalid_client`/`client_not_found` in the
  event log) as if the identity provider didn't exist.
- **`kc-federated-client`**: a new confidential, service-account client with
  `clientAuthenticatorType: "federated-jwt"` and two client attributes:
  - `jwt.credential.issuer`: `"external-issuer-demo"` — the **alias** of the trusted identity
    provider above (not a URL).
  - `jwt.credential.sub`: `"workload-a"` — the external subject this specific client trusts; any
    other `sub` (even one signed by the same trusted issuer, like `workload-b`'s) is rejected.

## Setup

```
podman-compose -f podman-compose.yml -f 05-federated-client-authentication/podman-compose.federated.yml up -d
cd 05-federated-client-authentication
./federated-client-auth-demo.sh
```

The script, against the running stack:
1. Gets an access token from `external-issuer-demo` for `workload-a` (a normal client-credentials
   grant) — this token *is* the federated credential, decoded and shown so its `iss`/`aud`/`sub`
   claims are visible.
2. `POST`s it to `kc-features-demo`'s token endpoint as `client_assertion` (with
   `client_assertion_type=urn:ietf:params:oauth:client-assertion-type:jwt-bearer` and
   `client_id=kc-federated-client`, no `client_secret` field at all) — accepted, `kc-features-demo`
   issues its own access token for `kc-federated-client`.
3. Does the same with a token from `workload-b` instead — rejected: right issuer, wrong subject.
4. Does the same with a legitimate `workload-a` token whose signature has been tampered —
   rejected: signature verification fails.
5. Uses one `workload-a` token successfully, then replays the *exact same* token a second time —
   rejected with `"Token reuse detected"`: Keycloak tracks each assertion's `jti` and refuses to
   accept it twice (replay protection the spec leaves as a MAY — Keycloak enforces it by default).

### Sample output

```
=== 1. Get an access token from the EXTERNAL issuer (workload-a) - this is the federated credential ===
External token's claims (iss/aud/sub are what Keycloak will check):
{
  "iss": "http://localhost:8080/realms/external-issuer-demo",
  "aud": "http://localhost:8080/realms/kc-features-demo",
  "sub": "workload-a",
  ...
}

=== 2. Present it as client_assertion to kc-features-demo's token endpoint - no client secret sent at all ===
{"access_token":"...","token_type":"Bearer",...}
HTTP 200

=== 3. Rejected: a token from workload-b - same trusted issuer, but an untrusted subject ===
{"error":"invalid_client","error_description":"Invalid client or Invalid client credentials"}
HTTP 401

=== 4. Rejected: the legitimate workload-a token, with its signature tampered ===
{"error":"invalid_client","error_description":"Invalid client or Invalid client credentials"}
HTTP 401

=== 5. Rejected: replaying the exact same workload-a token a second time (reuse detection) ===
First use:
HTTP 200
Replay:
{"error":"invalid_client","error_description":"Token reuse detected"}
HTTP 400
```

## The claims Keycloak actually validates

Per Keycloak's own `FederatedJWTClientAuthenticator`/`DefaultClientAssertionStrategy` source and
test suite (`BaseClientAuthTest`), an incoming `client_assertion` is checked as:

- **`iss`** — looked up against every enabled identity provider's `issuer` config in the realm
  (not the IdP alias). No match → treated as if the client doesn't exist (`client_not_found`).
- **`sub`** together with the matched IdP's **alias** — looked up against clients whose
  `jwt.credential.issuer`/`jwt.credential.sub` attributes match exactly. No match → same
  `client_not_found` outcome, whether the issuer was right or wrong.
- **`aud`** — must be accepted as the client's audience. Keycloak rejects a `client_assertion`
  carrying more than one audience value outright (`"Multiple audiences not allowed"`), and by
  default expects the relying realm's own issuer URL; an identity-provider option,
  `allowClientIdAsAudience`, can instead accept the external IdP's own `clientId` config value as
  the audience (not used in this chapter, since a clean single-purpose audience mapper is simpler
  to set up here).
- **Signature** — verified against the identity provider's JWKS (`jwksUrl`/`useJwksUrl`), exactly
  like verifying any other OIDC-issued token.
- **`exp`** — must be in the future, as usual.
- **`jti`** — tracked per issuer to reject reuse, unless the identity provider explicitly opts in
  to `supportsClientAssertionReuse`.

This is also why an **OIDC identity provider must opt in explicitly** with
`supportsClientAssertions: "true"` before any of this runs at all — a realm can broker logins
against an OIDC IdP without that IdP ever being eligible as a client-authentication trust anchor,
and the two behaviors are deliberately independent switches.

## Scope note

This chapter sticks to the external-OIDC variant with client-credentials-grant tokens as the
federated credential, the only variant genuinely reproducible against this repo's local-only base
stack. SPIFFE JWT-SVID and Kubernetes service-account-token federation work through the same
`federated-jwt` authenticator and the same `iss`/`sub`/`aud` contract — the differences are entirely
in *how* the identity provider resolves claims (a SPIFFE trust-domain bundle endpoint instead of a
standard JWKS URL, and a Kubernetes API server's own `/.well-known/openid-configuration`/JWKS
instead of a generic IdP) — but this chapter doesn't attempt to simulate either without real
SPIFFE/Kubernetes infrastructure to verify against.

## Gotchas

1. **`supportsClientAssertions` is not on by default and isn't exposed as an obvious toggle in the
   generic "create identity provider" flow** — it's a plain config-map key
   (`OIDCIdentityProviderConfig.SUPPORTS_CLIENT_ASSERTIONS`) that has to be set explicitly in the
   realm export's `identityProviders[].config`. Leaving it off produces no error anywhere — the
   token request just comes back `invalid_client`/`"Invalid client or Invalid client credentials"`,
   identical to a wrong-subject or bad-signature failure, with no hint in the response as to which
   check actually failed. The real reason only shows up as `client_not_found` in the server's
   `CLIENT_LOGIN_ERROR` event log.
2. **`aud` must be a single value.** The default access token issued by a client-credentials grant
   in a fresh realm often carries a second, automatic `account` audience (from the built-in `roles`
   client scope's `oidc-audience-resolve-mapper`). Keycloak's assertion validator rejects multi-value
   `aud` outright (`"Multiple audiences not allowed"`) rather than accepting it if any one value
   matches — the external token's client needs a `defaultClientScopes` list that excludes `roles`
   (or an equivalent fix), plus an explicit audience mapper pinning `aud` to the relying realm's
   issuer URL.
3. **`jwt.credential.sub` has to match the JWT's `sub` claim exactly, not `preferred_username`.**
   A Keycloak-issued service-account token's `sub` is the service-account user's internal UUID
   (e.g. `4f11e7c5-287d-...`), not a human-readable value like `service-account-workload-a` — easy
   to assume otherwise since that string *is* the `preferred_username` claim on the same token.
   Since that UUID is also randomly regenerated on every fresh realm import (no explicit user ID
   pinned), this chapter overrides `sub` with a hardcoded-claim protocol mapper to a fixed string
   instead, so the walkthrough stays reproducible across `podman-compose down -v && up`.
4. **A flipped base64url character right at the end of a JWT signature can accidentally still
   verify.** This chapter's "tampered signature" rejection case originally flipped the token's very
   last character and got back a valid `200` — the last character of a base64url group can encode
   unused padding bits that don't affect the decoded bytes at all. Flipping a character in the
   *middle* of the signature segment instead reliably corrupts it.
