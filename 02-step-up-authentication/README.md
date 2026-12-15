# Chapter 02: Step-up authentication

**Step-up authentication** lets a single realm demand different authentication strength for
different situations — a low-value action might accept password-only, while a higher-value one
(viewing a payment method, changing security settings) forces a second factor, even for a user
who already has a valid session. Keycloak implements this via **ACR** (Authentication Context
Class Reference) and **LoA** (Level of Authentication): the realm maps named/numeric ACR values
to numeric LoA levels, authentication flows are built so that reaching a given LoA requires
specific credentials, and a client's authorization request asks for the ACR it needs via the
`acr_values` or `claims` parameter.

Unlike passkeys, there's no browser-only ceremony involved here — step-up operates on the normal
authorization code (browser) login, so this chapter drives the whole thing with curl: GET the
authorization endpoint, POST the login form, optionally POST an OTP, then exchange the code for
a token and inspect its `acr` claim.

## What's in the realm

- **`attributes.acr.loa.map`** (realm attribute): `{"silver":"1","gold":"2"}` — maps the named ACR
  values this chapter uses to numeric LoA levels. This is the exact field the admin console's
  *Realm settings → General → User registration* ACR-to-LoA mapping table writes to.
- **`browserFlow: "browser-step-up"`**: a realm-level override pointing at a custom copy of the
  built-in `browser` flow (`authenticationFlows` in the realm export), structured like this:

  ```
  browser-step-up (top level)
  ├─ Cookie                           ALTERNATIVE
  ├─ Identity Provider Redirector     ALTERNATIVE
  └─ forms                            ALTERNATIVE
     ├─ silver subflow                CONDITIONAL
     │  ├─ Condition - Level of Authentication (level=1, max-age=36000)   REQUIRED
     │  └─ Username Password Form                                         REQUIRED
     └─ gold subflow                  CONDITIONAL
        ├─ Condition - Level of Authentication (level=2, max-age=0)       REQUIRED
        └─ OTP Form                                                       REQUIRED
  ```

  The `Condition - Level of Authentication` executions use provider ID
  `conditional-level-of-authentication`, configured via `authenticatorConfig` entries with keys
  `loa-condition-level` and `loa-max-age` (the literal config property names Keycloak's
  `ConditionalLoaAuthenticatorFactory` declares).

- **`kc-basics-client`** gets `standardFlowEnabled: true` (so it can drive a browser/authorization
  code login, not just Direct Grant), a `pkce.code.challenge.method: "S256"` attribute, a
  `minimum.acr.value: "silver"` attribute (every login to this client requires at least password),
  `"acr"` added to its `defaultClientScopes` (without it the token has no `acr` claim at all
  — see gotchas below), and (for the demo app below) `"profile"` added too (so `preferred_username`
  shows up in the ID token) plus `http://localhost:4001/callback` added to `redirectUris`.

## Why the flow is structured this way

The password form lives **inside** the "silver" conditional subflow, not before it. This mirrors
Keycloak's own `LevelOfAssuranceFlowTest` test fixture, and it matters: `ConditionalLoaAuthenticator`
treats a session that has never reached *any* LoA as automatically under-authenticated,
regardless of what ACR was actually requested — so if nothing records LoA 1 after the password
step, the "gold" condition would unconditionally force OTP on every single login, request silver
or not. Nesting the password form inside the "silver" gate means finishing that subflow always
records LoA 1 (`max-age: 36000`, matching the default SSO Session Max, so it's remembered for the
session), giving the "gold" condition after it a real baseline to compare the request against.
`max-age: 0` on "gold" means that level is never considered "already satisfied" by a past
authentication — it must be proven fresh every time it's requested.

## Setup

```
podman-compose up -d
cd 02-step-up-authentication
./step-up-demo.sh silver
./step-up-demo.sh gold
```

The script does, against the running base stack:
1. `GET /protocol/openid-connect/auth` with `client_id=kc-basics-client`, `response_type=code`,
   PKCE (`S256`), and `acr_values=<silver|gold>`.
2. Scrapes the login form and `POST`s `alice` / `alice-password`.
3. If the response shows the OTP form, computes a TOTP code against the baseline secret seeded in
   Chapter 01 (`BX3YRJ22AMR6RR2S`) and `POST`s it.
4. Exchanges the resulting authorization code for tokens and decodes the `acr` claim from the ID
   token.

### `./step-up-demo.sh silver` — requested ACR already satisfied by password alone

```
=== 1. GET the authorization endpoint, requesting acr_values=silver ===
=== 2. POST username + password ===
>>> No step-up: login completed with password alone
=== 3. Exchange the authorization code for tokens ===
id_token acr claim: silver
```

### `./step-up-demo.sh gold` — requested ACR exceeds the session, OTP required

```
=== 1. GET the authorization endpoint, requesting acr_values=gold ===
=== 2. POST username + password ===
>>> Step-up triggered: OTP form shown after password
    Submitting TOTP code: 861189
=== 3. Exchange the authorization code for tokens ===
id_token acr claim: gold
```

Both requests go to the same client, same user, same flow — the only difference is the
`acr_values` query parameter, and the server enforces the right factor count for the level asked.

## Requesting ACR: `acr_values` vs. the `claims` parameter

OIDC gives two ways to ask for an ACR on the authorization request:

- **`acr_values=gold`** (used above) — a space-separated list of acceptable ACR values, treated as
  a **non-essential** ("I'd prefer this, but don't fail if you can't give it to me") hint.
- **`claims={"id_token":{"acr":{"essential":true,"value":"gold"}}}`** (URL-encoded) — the same
  request but marked **essential**. This repo verified both forms trigger the same step-up
  behavior for an authenticated request; `claims` is the only way to mark the requirement as
  essential, and is also how a *list* of acceptable values (`"values": [...]`) instead of a single
  one would be expressed.

A client can also set a **`default.acr.values`** attribute (e.g. `"silver"`) so every authorization
request to it implicitly requests that ACR without the caller specifying `acr_values` at all —
not used in this chapter's walkthrough, but worth knowing about when a client should always demand
a baseline level.

## The SAML extension (26.6/26.7): a real, verified walkthrough

Step-up authentication originally only worked for OIDC clients. **Step-up Authentication SAML**
is this chapter's actually-new piece for 26.x: upstream Keycloak shipped it as a **preview**
feature (`step-up-authentication-saml`) in 26.6, then promoted it to a **supported** (but
still disabled-by-default) feature in 26.7. RHBK 26.6 predates the feature entirely, so this
section switches to **community Keycloak 26.8.2** with the feature explicitly turned on — the
only part of this chapter that doesn't run against the shared RHBK base stack:

```
podman-compose -f ../podman-compose.yml -f podman-compose.saml.yml up -d
```

(`podman-compose.saml.yml` overrides the image to `quay.io/keycloak/keycloak:26.8.2` and the
command to `start-dev --import-realm --features=step-up-authentication-saml`.)

### What's in the realm for SAML

- **`attributes.acr.uri.map`**: `{"silver":"urn:oasis:names:tc:SAML:2.0:ac:classes:PasswordProtectedTransport","gold":"urn:oasis:names:tc:SAML:2.0:ac:classes:TimeSyncToken"}`
  — a **second, separate** realm attribute (`Constants.ACR_URI_MAP`, literal key `acr.uri.map`)
  alongside the existing `acr.loa.map`. This is the realm attribute the admin console's third
  "URI" column writes to. **It does not merge into `acr.loa.map`** — see gotchas below for why
  that distinction matters.
- **`kc-saml-sp`**: a new, unsigned SAML client (`protocol: "saml"`) with
  `saml.client.signature: "false"` and `saml.server.signature: "false"` (no key material needed
  for this demo — the script decodes the response itself instead of running a real ACS server),
  and `saml_assertion_consumer_url_post` pointing at a URL that's never actually served.

### `./saml-step-up-demo.sh silver` / `gold`

The script builds a `<samlp:AuthnRequest>` with a `<samlp:RequestedAuthnContext Comparison="exact">`
naming one of the two URIs above, deflates + base64-encodes it for the HTTP-Redirect binding, GETs
the realm's `/protocol/saml` endpoint with it (driving the **same** `browser-step-up` flow the OIDC
walkthrough uses — the flow is protocol-agnostic), handles the resulting login form (and OTP form,
if triggered) exactly like `step-up-demo.sh`, then — since Keycloak responds with an HTTP-POST
binding (an HTML page that auto-submits a `SAMLResponse` to the ACS URL) — scrapes that hidden
field itself, base64-decodes it, and extracts `<AuthnContextClassRef>` from the assertion.

```
########## SILVER ##########
=== 1. Build and send a SAML AuthnRequest requesting RequestedAuthnContext=urn:oasis:names:tc:SAML:2.0:ac:classes:PasswordProtectedTransport ===
=== 2. POST username + password ===
>>> No step-up: login completed with password alone
=== 3. Extract and decode the SAMLResponse from the auto-submitting POST-binding page ===
AuthnContextClassRef in SAML response: urn:oasis:names:tc:SAML:2.0:ac:classes:PasswordProtectedTransport

########## GOLD ##########
=== 1. Build and send a SAML AuthnRequest requesting RequestedAuthnContext=urn:oasis:names:tc:SAML:2.0:ac:classes:TimeSyncToken ===
=== 2. POST username + password ===
>>> Step-up triggered: OTP form shown after password
    Submitting TOTP code: 818621
=== 3. Extract and decode the SAMLResponse from the auto-submitting POST-binding page ===
AuthnContextClassRef in SAML response: urn:oasis:names:tc:SAML:2.0:ac:classes:TimeSyncToken
```

Same realm, same `browser-step-up` flow, same user — a SAML `RequestedAuthnContext` triggers
exactly the OTP step-up an OIDC `acr_values=gold` request does, and the returned assertion's
`AuthnContextClassRef` reflects whichever level was actually reached, proving the SAML extension
rides on the same LoA machinery as the OIDC path rather than being a separate implementation.

Tear down this override stack with
`podman-compose -f ../podman-compose.yml -f podman-compose.saml.yml down` before going back to the
RHBK 26.6 base stack for the rest of this repo.

## Real-world scenario: a small demo app

The curl and SAML walkthroughs above prove the mechanism; they don't give much feel for *why*
step-up matters day to day. `app/` is a small "bank-like" Node/Express app that puts the same
`browser-step-up` flow behind two realistic actions:

- **View profile** (`/profile`) — low-value, reachable as soon as you're logged in at "silver"
  (password only).
- **Wire transfer settings** (`/wire-transfer`) — high-value, requires "gold". If the session's
  `acr` claim isn't already "gold", the app redirects back to Keycloak with `acr_values=gold`;
  because the "gold" LoA condition has `max-age: 0`, this re-prompts for OTP *every time*,
  regardless of how long the "silver" SSO session has been alive.

It authenticates against the same `kc-basics-client` used by the curl walkthrough — an
authorization-code + PKCE login, a signed-ID-token check against the realm's JWKS, and the `acr`
claim read straight out of the verified ID token. See `app/README.md` for setup/run instructions.

```
podman-compose up -d
cd 02-step-up-authentication/app && npm install && npm start
```

Then, in a browser, go to http://localhost:4001/, log in as `alice` / `alice-password`, view the
profile page (no step-up), then click through to "wire transfer settings" — you'll be bounced
back to Keycloak for an OTP before the page renders. Verified end-to-end with a scripted headless
run (Playwright, same approach as Chapter 01): login → profile (acr=silver, no prompt) → click
wire-transfer → redirected to Keycloak → OTP form shown directly (SSO cookie already covers
username/password) → submit TOTP → lands on wire-transfer (acr=gold) → profile still reachable
afterwards without re-prompting.

**Further reading**: two articles on step-up authentication in Keycloak by this repo's author:
- [Step-up authentication in Keycloak](https://medium.com/@rishabhsvats/step-up-authentication-in-keycloak-a1de715e5b28)
- [Client-based step-up authentication in Keycloak](https://medium.com/@rishabhsvats/client-based-step-up-authentication-in-keycloak-331c0e2e3f19)

## Gotchas

1. **`description` fields in realm-export `authenticationFlows` are capped at 255 characters** —
   RHBK's `AUTHENTICATION_FLOW.DESCRIPTION` column is a `VARCHAR(255)`. A longer description
   fails the whole realm import with a SQL error (`Value too long for column`) and the container
   exits; the error only shows up in container logs, not anywhere in the Admin Console.
2. **Don't mix `REQUIRED` and `ALTERNATIVE` executions as siblings in the same flow/subflow.**
   Keycloak logs `REQUIRED and ALTERNATIVE elements at same level! Those alternative executions
   will be ignored` and then fails authentication with a generic `invalid_user_credentials`/"We are
   sorry..." page that has nothing to do with the actual password — the real cause only appears as
   a `WARN` in server logs. This chapter's first draft put the step-up subflow as a `REQUIRED`
   sibling of the `ALTERNATIVE` forms subflow at the top level; the fix was nesting the step-up
   conditionals *inside* `forms` instead.
3. **A client's `defaultClientScopes` list is literal, not additive.** `kc-basics-client` already
   narrows this to just `["roles"]` (from the base stack scaffold) — without explicitly adding
   `"acr"` to it, tokens issued to this client never carry an `acr` claim at all, regardless of how
   correctly the flow and realm ACR mapping are configured. Always add `"acr"` explicitly if you
   need to inspect ACR/LoA behavior like this chapter does.
4. **The SAML URI-to-LoA mapping is a *second* realm attribute, not extra keys in `acr.loa.map`.**
   It's tempting to add SAML `AuthnContextClassRef` URIs directly as keys into `acr.loa.map` (it's
   just a JSON map, nothing stops you) — this *imports* fine and produces no error, but Keycloak's
   realm-level `AcrUtils.getUriLoaMap()` only joins `acr.loa.map` (ACR name → LoA) with a
   **separate** `acr.uri.map` (ACR name → URI) attribute to build the ACR-string-to-URI-to-LoA
   three-column mapping the SAML path actually uses. Putting URIs straight into `acr.loa.map`
   leaves `acr.uri.map` empty, so the join finds nothing, every requested `AuthnContextClassRef`
   fails to resolve, and every login silently returns `AuthnContextClassRef:
   urn:oasis:names:tc:SAML:2.0:ac:classes:unspecified` with no step-up at all and no error anywhere
   — this was the first thing this chapter's SAML walkthrough got wrong, and nothing in the logs
   flags it.
