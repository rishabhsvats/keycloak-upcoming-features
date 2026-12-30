# Chapter 18: MCP Authorization Server support

The [Model Context Protocol](https://modelcontextprotocol.io/) (MCP) lets an AI client (e.g. Claude
Desktop, VS Code, a custom agent) talk to a remote MCP server over a standard tool-calling wire
protocol. MCP's **authorization spec** layers standard OAuth 2.1 on top of that: the MCP server is
an OAuth **resource server**, the MCP client is an OAuth **client**, and some OAuth **Authorization
Server** issues the access tokens the client presents to the server. Keycloak's role here is exactly
that third one -- **Keycloak does not ship an MCP server**. It added native support for acting as the
**OAuth 2.1 Authorization Server an MCP deployment delegates to**, the same way it already acts as an
Authorization Server for any other OAuth client/resource-server pair.

Three things are demonstrated below, each against a progressively newer revision of the MCP
authorization spec:

1. **Baseline (2025-03-26)**: plain OAuth 2.1 Authorization Code + PKCE, with MCP-shaped scopes
   (`mcp:tools`, `mcp:resources`, `mcp:prompts`) and an audience bound to the MCP server client.
   Keycloak needs **no special configuration** for this -- it's already conformant.
2. **Resource Indicators / RFC 8707 (2025-06-18+)**: the MCP client sends a `resource` parameter
   naming the exact MCP server URL it wants a token for; Keycloak narrows the token's `aud` to just
   that value and rejects a `resource` it doesn't recognize with `invalid_target`.
3. **CIMD -- Client ID Metadata Document (2025-06-18+)**: instead of pre-registering every MCP
   client, the client's `client_id` *is* a URL pointing at a small JSON document describing itself;
   Keycloak fetches that document on first use and dynamically registers the client from it.

## Version and feature-flag decision

Both Resource Indicators (flag `resource-indicators`) and CIMD (flag `cimd`) are **experimental**
features. CIMD shipped in upstream Keycloak 26.6.0; Resource Indicators' tracking issue
(keycloak/keycloak#41521) suggested it might land later (~26.8), so this chapter followed the same
verify-don't-assume process as Chapters 15-17.

**Confirmed at runtime**: both flags are not only *accepted* at startup by RHBK 26.6.10
(`registry.redhat.io/rhbk/keycloak-rhel9:26.6`, the same image this project uses everywhere else) --
they are **fully functional**. Starting the server with `--features=cimd,resource-indicators` logs

```
WARN  [org.keycloak.common.Profile] (main) Experimental features enabled: cimd:v1, resource-indicators:v1
```

and every token request/response in this chapter (baseline, Resource Indicators narrowing +
rejection, and the full CIMD dynamic-registration flow) was run end-to-end against this exact RHBK
26.6.10 image and produced the real captured output shown below. **This chapter does not need the
community Keycloak 26.8.2 fallback at all** -- unlike Chapters 15 and 16, it's just the base image's
existing command with two extra flags:

```
podman-compose -f podman-compose.yml -f 18-mcp-authz-server/podman-compose.mcp.yml up -d
```

Getting there required reverse-engineering two wrong assumptions along the way (see "Key facts and
gotchas" below) -- accepting a flag at startup is not proof a feature works; both features were
exercised against real requests before this chapter's design was finalized.

`podman-compose.mcp.yml` also starts a second, tiny service, `mcp-client-metadata`, which serves the
static Client ID Metadata Document used in the CIMD demo (`18-mcp-authz-server/mcp-client-metadata/mcp-client.json`)
over plain HTTP on the compose network -- standing in for a real MCP client's own public metadata
endpoint.

## What's in the realm

**`realm-exports/kc-features-demo.json`:**
- **`mcp-server`**: a `bearerOnly` client with no real purpose except carrying the
  **`resource_url`** attribute (`https://mcp-server-demo.local/mcp`) that Resource Indicators checks
  the `resource` request parameter against. Nothing ever authenticates *as* this client.
- **`kc-mcp-client`**: a public, standard-flow + PKCE client standing in for an MCP client. It
  carries an `oidc-audience-mapper` with `included.client.audience: mcp-server` (so every token it
  gets already carries `mcp-server`'s client ID as an audience by default -- the mechanism Resource
  Indicators later narrows down to `mcp-server`'s `resource_url` value), and the three custom
  **optional client scopes** below.
- **`mcp:tools` / `mcp:resources` / `mcp:prompts`** client scopes: plain scope markers (no protocol
  mappers) so a token's `scope` claim can look MCP-conformant, e.g. `"scope": "mcp:resources
  mcp:tools mcp:prompts"` as shown in Keycloak's own MCP docs.
- **`clientProfiles.profiles`** / **`clientPolicies.policies`**: a `cimd-mcp-client-profile`
  (executor `client-id-metadata-document`) and `cimd-mcp-client-policy` (condition `client-id-uri`)
  that together let any authorization request whose `client_id` is an `http(s)://` URL under the
  `mcp-client-metadata` host resolve dynamically via CIMD instead of 404ing with "Client not found."

`18-mcp-authz-server/mcp-client-metadata/mcp-client.json` is the static CIMD document served by the
`mcp-client-metadata` compose service; `bob` (the base realm's ordinary user) is reused as the
logging-in user throughout.

## Setup

```
podman-compose -f podman-compose.yml -f 18-mcp-authz-server/podman-compose.mcp.yml up -d
cd 18-mcp-authz-server
```

The full sequence below is also captured in `./mcp-demo.sh` if you'd rather run it in one shot.
Otherwise, work through the numbered steps below one at a time -- each is a small, self-contained
`curl`/shell snippet, carrying forward variables the next step needs. Each OAuth round trip drives a
real browser-style login via `curl` (cookie jar + scraping the login form's `action=` URL), the same
pattern Chapter 08 uses.

```bash
export BASE="http://localhost:8080/realms/kc-features-demo"
export CLIENT_ID="kc-mcp-client"
export REDIRECT_URI="https://mcp-client-demo.local/callback"
export RESOURCE="https://mcp-server-demo.local/mcp"
```

## 1. Baseline (MCP spec 2025-03-26): Authorization Code + PKCE, MCP-shaped scopes

No `resource` parameter, no CIMD -- just a standard OAuth 2.1 Authorization Code + PKCE login
requesting the three MCP scopes. This is the "already conformant, no special config" flow.

```bash
CODE_VERIFIER="base-line-pkce-verifier-0123456789ABCDEFGHIJ"
CODE_CHALLENGE=$(printf '%s' "$CODE_VERIFIER" | openssl dgst -binary -sha256 | openssl base64 -A | tr '+/' '-_' | tr -d '=')
JAR=$(mktemp)

AUTH_URL="$BASE/protocol/openid-connect/auth?client_id=$CLIENT_ID&response_type=code&redirect_uri=$(python3 -c "import urllib.parse;print(urllib.parse.quote('$REDIRECT_URI',safe=''))")&scope=$(python3 -c "import urllib.parse;print(urllib.parse.quote('openid mcp:tools mcp:resources mcp:prompts',safe=''))")&code_challenge=$CODE_CHALLENGE&code_challenge_method=S256"
curl -s -L -c "$JAR" -b "$JAR" -o /tmp/baseline_login.html "$AUTH_URL"
FORM_ACTION=$(grep -o 'action="[^"]*"' /tmp/baseline_login.html | head -1 | sed 's/action="//;s/"$//' | sed 's/\&amp;/\&/g')

CODE=$(curl -s --max-redirs 0 -c "$JAR" -b "$JAR" -D - -o /dev/null \
  --data-urlencode "username=bob" --data-urlencode "password=bob-password" --data-urlencode "login=Sign In" \
  "$FORM_ACTION" | grep -i "^location" | python3 -c "
import sys, urllib.parse
loc = sys.stdin.read().split(': ', 1)[1]
print(urllib.parse.parse_qs(urllib.parse.urlparse(loc).query)['code'][0])
")
rm -f "$JAR"
echo "CODE=$CODE"

curl -s -X POST "$BASE/protocol/openid-connect/token" \
  -d grant_type=authorization_code -d client_id="$CLIENT_ID" -d code="$CODE" \
  --data-urlencode "redirect_uri=$REDIRECT_URI" -d code_verifier="$CODE_VERIFIER" \
  -w '\nHTTP %{http_code}\n' -o /tmp/tok_baseline.json
```

**Actual output** (`CODE=...` then the token response's decoded payload):

```
CODE=2d37c084-56b5-9f8b-f7a8-f62161b9d73c.q1PE5i9Z9BdR8Q-ZmObWV-BU.d05cd261-cd9a-4215-89b9-1e2d653d7b27

HTTP 200
```

```json
{
  "iss": "http://localhost:8080/realms/kc-features-demo",
  "aud": "mcp-server",
  "typ": "Bearer",
  "azp": "kc-mcp-client",
  "scope": "openid mcp:tools mcp:prompts mcp:resources"
}
```

(decoded with: `python3 -c "import json,base64,sys; d=json.load(open('/tmp/tok_baseline.json')); p=d['access_token'].split('.')[1]; p+='='*(-len(p)%4); print(json.dumps(json.loads(base64.urlsafe_b64decode(p)), indent=2))"`,
trimmed to the interesting claims here and in every step below)

Already MCP-conformant: a scope-shaped `scope` claim, and `aud` is bound to the MCP server's client
ID by the audience mapper -- no `resource` parameter or CIMD needed for this spec revision.

## 2. Resource Indicators (RFC 8707): narrow the audience with `resource=`

Add a `resource` parameter matching `mcp-server`'s `resource_url` attribute to both the
authorization request and the token request (RFC 8707 requires they match). Keycloak narrows `aud`
to exactly that URL instead of the client-ID-shaped default from step 1.

```bash
CODE_VERIFIER="resource-indicator-pkce-verifier-01234567890"
CODE_CHALLENGE=$(printf '%s' "$CODE_VERIFIER" | openssl dgst -binary -sha256 | openssl base64 -A | tr '+/' '-_' | tr -d '=')
JAR=$(mktemp)

AUTH_URL="$BASE/protocol/openid-connect/auth?client_id=$CLIENT_ID&response_type=code&redirect_uri=$(python3 -c "import urllib.parse;print(urllib.parse.quote('$REDIRECT_URI',safe=''))")&scope=$(python3 -c "import urllib.parse;print(urllib.parse.quote('openid mcp:tools',safe=''))")&code_challenge=$CODE_CHALLENGE&code_challenge_method=S256&resource=$(python3 -c "import urllib.parse;print(urllib.parse.quote('$RESOURCE',safe=''))")"
curl -s -L -c "$JAR" -b "$JAR" -o /tmp/ri_login.html "$AUTH_URL"
FORM_ACTION=$(grep -o 'action="[^"]*"' /tmp/ri_login.html | head -1 | sed 's/action="//;s/"$//' | sed 's/\&amp;/\&/g')

CODE=$(curl -s --max-redirs 0 -c "$JAR" -b "$JAR" -D - -o /dev/null \
  --data-urlencode "username=bob" --data-urlencode "password=bob-password" --data-urlencode "login=Sign In" \
  "$FORM_ACTION" | grep -i "^location" | python3 -c "
import sys, urllib.parse
loc = sys.stdin.read().split(': ', 1)[1]
print(urllib.parse.parse_qs(urllib.parse.urlparse(loc).query)['code'][0])
")
rm -f "$JAR"

curl -s -X POST "$BASE/protocol/openid-connect/token" \
  -d grant_type=authorization_code -d client_id="$CLIENT_ID" -d code="$CODE" \
  --data-urlencode "redirect_uri=$REDIRECT_URI" -d code_verifier="$CODE_VERIFIER" \
  --data-urlencode "resource=$RESOURCE" \
  -w '\nHTTP %{http_code}\n' -o /tmp/tok_ri.json
```

**Actual output:**

```
HTTP 200
```

```json
{
  "iss": "http://localhost:8080/realms/kc-features-demo",
  "aud": "https://mcp-server-demo.local/mcp",
  "typ": "Bearer",
  "azp": "kc-mcp-client",
  "scope": "openid mcp:tools"
}
```

`aud` is now exactly `$RESOURCE`, not `mcp-server` (the client ID) or a list -- RFC 8707's whole
point: the token is scoped to a single named resource, not every audience the client happens to be
allowed.

## 3. Resource Indicators: a `resource=` Keycloak doesn't recognize is rejected

Same client, same flow, but `resource` now names a server `mcp-server` was never configured for.

```bash
RESOURCE_BAD="https://evil-server.example/mcp"
CODE_VERIFIER="mismatch-pkce-verifier-0123456789ABCDEFGHIJ"
CODE_CHALLENGE=$(printf '%s' "$CODE_VERIFIER" | openssl dgst -binary -sha256 | openssl base64 -A | tr '+/' '-_' | tr -d '=')
JAR=$(mktemp)

AUTH_URL="$BASE/protocol/openid-connect/auth?client_id=$CLIENT_ID&response_type=code&redirect_uri=$(python3 -c "import urllib.parse;print(urllib.parse.quote('$REDIRECT_URI',safe=''))")&scope=$(python3 -c "import urllib.parse;print(urllib.parse.quote('openid mcp:tools',safe=''))")&code_challenge=$CODE_CHALLENGE&code_challenge_method=S256&resource=$(python3 -c "import urllib.parse;print(urllib.parse.quote('$RESOURCE_BAD',safe=''))")"
curl -s -L -c "$JAR" -b "$JAR" -o /tmp/mismatch_login.html "$AUTH_URL"
FORM_ACTION=$(grep -o 'action="[^"]*"' /tmp/mismatch_login.html | head -1 | sed 's/action="//;s/"$//' | sed 's/\&amp;/\&/g')

CODE=$(curl -s --max-redirs 0 -c "$JAR" -b "$JAR" -D - -o /dev/null \
  --data-urlencode "username=bob" --data-urlencode "password=bob-password" --data-urlencode "login=Sign In" \
  "$FORM_ACTION" | grep -i "^location" | python3 -c "
import sys, urllib.parse
loc = sys.stdin.read().split(': ', 1)[1]
print(urllib.parse.parse_qs(urllib.parse.urlparse(loc).query)['code'][0])
")
rm -f "$JAR"

curl -s -X POST "$BASE/protocol/openid-connect/token" \
  -d grant_type=authorization_code -d client_id="$CLIENT_ID" -d code="$CODE" \
  --data-urlencode "redirect_uri=$REDIRECT_URI" -d code_verifier="$CODE_VERIFIER" \
  --data-urlencode "resource=$RESOURCE_BAD" \
  -w '\nHTTP %{http_code}\n'
```

**Actual output:**

```json
{"error":"invalid_target","error_description":"The requested resource is invalid, missing, unknown, or malformed."}
```
```
HTTP 400
```

Exactly the `invalid_target` error RFC 8707 defines -- Keycloak only narrows `aud` to resources it
can match against a registered client's `resource_url`; anything else is rejected outright, not
silently ignored.

## 4. CIMD: fetch the Client ID Metadata Document

The compose stack's `mcp-client-metadata` service serves a static document standing in for a real
MCP client's own public metadata endpoint. Keycloak (not you) is the one that needs to reach it --
from your shell, the equivalent published port is `8091`:

```bash
curl -s http://localhost:8091/mcp-client.json
```

**Actual output:**

```json
{
  "client_id": "http://mcp-client-metadata:8000/mcp-client.json",
  "client_name": "MCP Demo Client (CIMD)",
  "redirect_uris": ["https://mcp-client-demo.local/callback"],
  "token_endpoint_auth_method": "none",
  "grant_types": ["authorization_code", "refresh_token"],
  "response_types": ["code"]
}
```

Note `client_id` *is* this document's own URL (as the CIMD spec requires) -- but addressed by its
compose-internal DNS name (`mcp-client-metadata:8000`), which is what Keycloak actually resolves
server-side, not the host-published `localhost:8091` port you just used to inspect it.

## 5. CIMD: log in with `client_id` set to that URL -- no pre-registered client

No client named `http://mcp-client-metadata:8000/mcp-client.json` exists yet. Keycloak's
`cimd-mcp-client-policy` fires on the URL-shaped `client_id`, fetches the document above, and
registers a real client from it on the fly. This client gets a consent screen by default (dynamically
registered clients aren't pre-approved), so this walkthrough includes that step.

```bash
CLIENT_ID_URL="http://mcp-client-metadata:8000/mcp-client.json"
CLIENT_ID_URL_ENC=$(python3 -c "import urllib.parse;print(urllib.parse.quote('$CLIENT_ID_URL', safe=''))")
CODE_VERIFIER="cimd-demo-pkce-verifier-0123456789ABCDEFGHIJ"
CODE_CHALLENGE=$(printf '%s' "$CODE_VERIFIER" | openssl dgst -binary -sha256 | openssl base64 -A | tr '+/' '-_' | tr -d '=')
JAR=$(mktemp)

AUTH_URL="$BASE/protocol/openid-connect/auth?client_id=$CLIENT_ID_URL_ENC&response_type=code&redirect_uri=$(python3 -c "import urllib.parse;print(urllib.parse.quote('$REDIRECT_URI',safe=''))")&scope=openid&code_challenge=$CODE_CHALLENGE&code_challenge_method=S256"
curl -s -L -c "$JAR" -b "$JAR" -o /tmp/cimd_login.html "$AUTH_URL"
FORM_ACTION=$(grep -o 'action="[^"]*"' /tmp/cimd_login.html | head -1 | sed 's/action="//;s/"$//' | sed 's/\&amp;/\&/g')

curl -s -L -c "$JAR" -b "$JAR" -o /tmp/cimd_consent.html \
  --data-urlencode "username=bob" --data-urlencode "password=bob-password" --data-urlencode "login=Sign In" \
  "$FORM_ACTION"
CONSENT_ACTION=$(grep -o 'action="[^"]*"' /tmp/cimd_consent.html | head -1 | sed 's/action="//;s/"$//' | sed 's/\&amp;/\&/g')

CODE=$(curl -s --max-redirs 0 -c "$JAR" -b "$JAR" -D - -o /dev/null \
  --data-urlencode "accept=Yes" "http://localhost:8080${CONSENT_ACTION}" | grep -i "^location" | python3 -c "
import sys, urllib.parse
loc = sys.stdin.read().split(': ', 1)[1]
print(urllib.parse.parse_qs(urllib.parse.urlparse(loc).query)['code'][0])
")
rm -f "$JAR"
echo "CODE=$CODE"

curl -s -X POST "$BASE/protocol/openid-connect/token" \
  -d grant_type=authorization_code -d client_id="$CLIENT_ID_URL" -d code="$CODE" \
  --data-urlencode "redirect_uri=$REDIRECT_URI" -d code_verifier="$CODE_VERIFIER" \
  -w '\nHTTP %{http_code}\n' -o /tmp/tok_cimd.json
```

**Actual output:**

```
CODE=0a88f2ba-1c93-2ec2-08e6-c365a6d9fe2a.vwZUvrPsLTHJYN3KBD1XUE7s.249d9f31-3da7-4c78-8d46-ad8a04713a68

HTTP 200
```

```json
{
  "iss": "http://localhost:8080/realms/kc-features-demo",
  "typ": "Bearer",
  "azp": "http://mcp-client-metadata:8000/mcp-client.json",
  "scope": "openid"
}
```

`azp` is the full `client_id` URL, not a short slug -- this really is the dynamically-resolved CIMD
client, not something pre-registered in the realm export.

## 6. Confirm the dynamically-created client via the admin REST API

```bash
ADMIN_TOKEN=$(curl -s -X POST http://localhost:8080/realms/master/protocol/openid-connect/token \
  -d grant_type=password -d client_id=admin-cli -d username=admin -d password=admin \
  | python3 -c "import sys,json; print(json.load(sys.stdin)['access_token'])")

curl -s "http://localhost:8080/admin/realms/kc-features-demo/clients?clientId=$CLIENT_ID_URL_ENC" \
  -H "Authorization: Bearer $ADMIN_TOKEN" | python3 -m json.tool
```

**Actual output** (trimmed to the interesting fields):

```json
[
  {
    "clientId": "http://mcp-client-metadata:8000/mcp-client.json",
    "name": "MCP Demo Client (CIMD)",
    "clientAuthenticatorType": "none",
    "redirectUris": ["https://mcp-client-demo.local/callback"],
    "consentRequired": true,
    "standardFlowEnabled": true,
    "publicClient": true,
    "fullScopeAllowed": false,
    "attributes": {
      "consent.screen.text": "The client's hostname is mcp-client-metadata",
      "cimd.cache.expiry.time.in.sec": "1798625667"
    },
    "optionalClientScopes": ["offline_access"]
  }
]
```

This client exists nowhere in `realm-exports/kc-features-demo.json` -- Keycloak created it live from
the fetched document, inherited its `redirect_uris`/`token_endpoint_auth_method` (mapped to
`clientAuthenticatorType: none`, i.e. a public client), and attached its own `cimd.*` bookkeeping
attribute (a cache-expiry timestamp for the fetched document) plus a human-readable consent-screen
hint derived from the `client_id` URL's hostname.

## Cleanup

```
podman-compose -f podman-compose.yml -f 18-mcp-authz-server/podman-compose.mcp.yml down -v
```

## Key facts and gotchas discovered along the way

- **Accepting a feature flag at startup is not proof it works.** Both `cimd` and
  `resource-indicators` start cleanly on RHBK 26.6.10 with no warnings beyond the normal
  "Experimental features enabled" line -- but that only means the `Profile.Feature` enum entries
  exist in this build, not that the end-to-end behavior is implemented or wired up correctly. Both
  had to be exercised against a real token request/response (with a resource-server client actually
  configured) before concluding RHBK 26.6 "supports" them -- the conclusion in "Version and
  feature-flag decision" above is the result of that, not an assumption from the flag alone.
- **Resource Indicators matches against the token's *existing* audience list, not a global client
  registry.** Keycloak's `resource` parameter handling only considers audiences the token would
  already carry (via a normal `oidc-audience-mapper`) *before* narrowing -- it does not scan every
  client in the realm for a matching `resource_url`. Concretely: `kc-mcp-client`'s
  `included.client.audience: mcp-server` mapper has to exist first, putting `mcp-server`'s client ID
  into the token's default `aud`; only then does a `resource=` parameter matching `mcp-server`'s
  `resource_url` attribute cause Keycloak to swap that audience entry for the literal resource URL.
  Skip the audience mapper and every `resource=` request fails with `invalid_target`, even when the
  resource-server client's `resource_url` is set correctly -- this is **not** documented clearly and
  cost significant trial and error to work out by decompiling `ResourceIndicatorsPostProcessor`.
- **The client attribute is `resource_url`, exactly** (`ResourceIndicatorConstants.CLIENT_RESOURCE_URL_ATTRIBUTE`)
  -- confirmed directly from the Keycloak 26.6.10 and 26.8.2 service jars' bytecode, not just the
  prose docs.
- **CIMD's client-policy condition/executor configuration keys are hyphenated and *not* the obvious
  camelCase field names.** The REST payload must use the Jackson `@JsonProperty` wire names, which
  differ from the Java field names:
  - condition `client-id-uri`: `client-id-uri-scheme` (list) and
    `client-id-uri-allow-permitted-domains` (list) -- *not* `clientIdUriSchemes`/`trustedDomains`.
  - executor `client-id-metadata-document`: `cimd-allow-http-scheme` (bool),
    `cimd-allow-permitted-domains` (list), `cimd-restrict-same-domain` (bool),
    `cimd-required-properties` (list) -- *not* `allowHttpScheme`/`trustedDomains`/etc.
  Using the wrong (camelCase) names doesn't error -- Jackson silently leaves the fields unset/empty,
  so the condition quietly votes `NO` on every request and the symptom is an unhelpful generic
  `Client not found.` with zero logged explanation. This was only found by decompiling the
  `Configuration` inner classes' `RuntimeVisibleAnnotations`.
- **CIMD's executor validates *every* URI property in the fetched metadata document against the same
  trusted-domains list** -- not just the `client_id` URL's own host. A document whose `client_id`
  host is trusted but whose `redirect_uris` point to a different, untrusted domain fails with
  `Invalid Client ID: domain not allowed.` -- both domains (`mcp-client-metadata` for `client_id`,
  `mcp-client-demo.local` for the redirect URI) had to be listed in `cimd-allow-permitted-domains`.
- **`cimd-restrict-same-domain` must be `false`** for this chapter's setup, since the client's
  metadata-document host (`mcp-client-metadata`) and its redirect URI's host
  (`mcp-client-demo.local`) are deliberately different -- a completely normal shape for a real MCP
  client (metadata hosted at the vendor's domain, redirect URI on `localhost`/an app-specific
  domain). Keycloak's own docs note the same setting is turned off for real clients like VS Code and
  Claude Desktop for the same reason.
- **A CIMD-registered client only gets the realm's default scopes** (`offline_access` here) --
  *not* the custom `mcp:tools`/`mcp:resources`/`mcp:prompts` optional scopes assigned to
  `kc-mcp-client` in the realm export. Requesting those scopes for the CIMD client fails with
  `invalid_scope`, since a dynamically-resolved client was never granted them. The CIMD demo in this
  chapter intentionally only requests `scope=openid` for that reason -- CIMD solves *client
  identification*, not scope/audience binding (that's what Resource Indicators or a fallback
  audience mapper are for).
- **Without Resource Indicators enabled at all**, audience binding still works via a plain
  `oidc-audience-mapper` (as steps 1-2's baseline default `aud: mcp-server` already shows) -- this
  is the documented fallback path for the 2025-03-26 spec revision and for any deployment that
  can't/won't turn the experimental flag on.

## Specifications implemented

- [MCP Authorization](https://modelcontextprotocol.io/specification/draft/basic/authorization) --
  the spec this whole chapter targets; see also Keycloak's own
  ["Integrating with Model Context Protocol (MCP)"](https://www.keycloak.org/securing-apps/mcp-authz-server)
  guide, which this chapter's realm-config pattern follows.
- [RFC 6749 / OAuth 2.1 (draft)](https://datatracker.ietf.org/doc/html/draft-ietf-oauth-v2-1) --
  Authorization Code grant + mandatory PKCE, demonstrated in every step.
- [RFC 7636](https://datatracker.ietf.org/doc/html/rfc7636) -- PKCE, `S256` challenge method.
- [RFC 8707](https://datatracker.ietf.org/doc/html/rfc8707) -- Resource Indicators for OAuth 2.0,
  the `resource` parameter and `invalid_target` error demonstrated in steps 2-3.
- [RFC 8414](https://datatracker.ietf.org/doc/html/rfc8414) -- Authorization Server Metadata,
  exposed by Keycloak at `/realms/kc-features-demo/.well-known/openid-configuration` and consumed by
  any real MCP client/server pair to discover these endpoints (not separately exercised here, since
  this chapter talks to the token endpoint directly).
- Keycloak's experimental **Client ID Metadata Document (CIMD)** feature -- not yet a published RFC;
  tracked alongside the IETF OAuth working group's CIMD draft, demonstrated in steps 4-6.
