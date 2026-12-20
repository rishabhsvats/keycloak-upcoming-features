# Chapter 06: Standard Token Exchange V2

**Token Exchange V2 (Standard Token Exchange, RFC 8693)** lets one confidential client trade a
token it already holds for a different one, re-audienced/re-`azp`'d to a second client — without
the user authenticating again, and without the second client ever seeing the user's credentials.
It's been enabled by default since 26.2, and was promoted to a **fully supported** feature in
26.7.3 — a status bump, not a functional gate: this chapter runs it unchanged on this repo's
pinned **RHBK 26.6**, no `--features` flag or image swap needed.

**Scoped to same-realm, client-to-client exchange only.** V2 deliberately does *not* carry over
everything the deprecated legacy V1 flow could do:

- no **impersonation** (one client acting as an arbitrary user without that user's own token)
- no **cross-realm or external exchange** (trading a token from a different realm or an outside
  IdP)
- no **refresh-token exchange** (only access tokens can be the subject token)

Keycloak's own recommended replacement path for those external-facing V1 use cases is V2 plus
**JWT Authorization Grant (RFC 7523)** — covered next, in Chapter 07.

## What's in the realm

- **`kc-basics-client`** (the base realm's public Direct Grant client) gained an **audience mapper**
  (`audience-kc-token-exchange-client`, `oidc-audience-mapper` with
  `included.client.audience: kc-token-exchange-client`) — every token it issues now lists
  `kc-token-exchange-client` in `aud`. This is a prerequisite for the exchange below: Standard
  Token Exchange only accepts a subject token that **already carries the requesting client in its
  own `aud`** (unless the subject token was self-issued by the requester, which doesn't apply
  here).
- **`kc-token-exchange-client`** (new, confidential, `standard.token.exchange.enabled: "true"` —
  the one client-config switch this feature needs, visible on the client's Settings page as
  "Standard Token Exchange"). It also carries its **own** audience mapper, pointing at itself
  (`included.client.audience: kc-token-exchange-client`). That second mapper is the non-obvious
  part — see Gotchas.

## Setup

```
podman-compose up -d
```

## 1. Get bob's token from kc-basics-client

```bash
SUBJECT_TOKEN=$(curl -s -X POST http://localhost:8080/realms/kc-features-demo/protocol/openid-connect/token \
  -d client_id=kc-basics-client \
  -d grant_type=password \
  -d username=bob \
  -d password=bob-password \
  | python3 -c "import sys,json; print(json.load(sys.stdin)['access_token'])")

echo "$SUBJECT_TOKEN" | cut -d. -f2 | python3 -c "
import sys,base64,json
p = sys.stdin.read() + '=' * 3
print(json.dumps(json.loads(base64.urlsafe_b64decode(p)), indent=2))
"
```

**Expected result**: the decoded token shows `"azp": "kc-basics-client"` and
`"aud": ["kc-token-exchange-client", "account"]` — bob's token, but already naming
`kc-token-exchange-client` as an audience, thanks to `kc-basics-client`'s audience mapper.

## 2. Exchange it for a kc-token-exchange-client-audienced token

```bash
curl -s -X POST http://localhost:8080/realms/kc-features-demo/protocol/openid-connect/token \
  -d grant_type=urn:ietf:params:oauth:grant-type:token-exchange \
  -d client_id=kc-token-exchange-client \
  -d client_secret=kc-token-exchange-client-secret \
  -d subject_token="$SUBJECT_TOKEN" \
  -d subject_token_type=urn:ietf:params:oauth:token-type:access_token \
  -d audience=kc-token-exchange-client
```

**Expected result**: a fresh access token comes back (`"issued_token_type":
"urn:ietf:params:oauth:token-type:access_token"`). Decode it and compare to the subject token:
`sub` is unchanged (still bob), but `azp` and `aud` now both read `kc-token-exchange-client` — the
token has been re-issued as if `kc-token-exchange-client` itself were the party presenting it,
while still carrying bob's identity and realm roles.

```bash
EXCHANGED_TOKEN=$(curl -s -X POST http://localhost:8080/realms/kc-features-demo/protocol/openid-connect/token \
  -d grant_type=urn:ietf:params:oauth:grant-type:token-exchange \
  -d client_id=kc-token-exchange-client \
  -d client_secret=kc-token-exchange-client-secret \
  -d subject_token="$SUBJECT_TOKEN" \
  -d subject_token_type=urn:ietf:params:oauth:token-type:access_token \
  -d audience=kc-token-exchange-client \
  | python3 -c "import sys,json; print(json.load(sys.stdin)['access_token'])")

echo "$EXCHANGED_TOKEN" | cut -d. -f2 | python3 -c "
import sys,base64,json
p = sys.stdin.read() + '=' * 3
print(json.dumps(json.loads(base64.urlsafe_b64decode(p)), indent=2))
"
```

## 3. Confirm the exchanged token actually works

```bash
curl -s -X POST http://localhost:8080/realms/kc-features-demo/protocol/openid-connect/token/introspect \
  -d client_id=kc-token-exchange-client \
  -d client_secret=kc-token-exchange-client-secret \
  -d token="$EXCHANGED_TOKEN"
```

**Expected result**: `"active": true`, with `sub` still bob's user id and `azp`/`aud` reading
`kc-token-exchange-client` — the exchanged token introspects as a genuinely valid token, not just
a well-formed JWT.

## 4. Denial case: requesting an audience the exchanging client can't obtain

```bash
curl -s -w "\nHTTP %{http_code}\n" -X POST http://localhost:8080/realms/kc-features-demo/protocol/openid-connect/token \
  -d grant_type=urn:ietf:params:oauth:grant-type:token-exchange \
  -d client_id=kc-token-exchange-client \
  -d client_secret=kc-token-exchange-client-secret \
  -d subject_token="$SUBJECT_TOKEN" \
  -d subject_token_type=urn:ietf:params:oauth:token-type:access_token \
  -d audience=kc-dpop-client
```

**Expected result**: `{"error":"invalid_request","error_description":"Requested audience not
available: kc-dpop-client"}`, `HTTP 400` — `kc-dpop-client` is a real client in the realm, but
`kc-token-exchange-client` has no audience mapper naming it, so it can't be the `audience` of an
exchange it performs. See below for what this error actually means.

## Cleanup

```
podman-compose down
```

## How the `audience` parameter actually works (and the mapper it caught us on)

Token Exchange V2's `audience` request parameter does not *grant* an audience — it only
**narrows** the token Keycloak would otherwise issue to the *requesting* client, down to an
audience the requester could already obtain on a token of its own. The subject token carrying the
target client in its `aud` only satisfies the separate "is this requester even allowed to use this
subject token" check (step 1 in the realm config above); it does nothing toward the `audience`
parameter itself.

Concretely, the first version of this chapter's realm config gave `kc-token-exchange-client` *no*
mapper of its own. Every piece looked right — `standard.token.exchange.enabled` was on,
`kc-basics-client`'s subject token already listed `kc-token-exchange-client` in `aud` — yet the
exchange failed outright:

```
{"error":"invalid_request","error_description":"Requested audience not available: kc-token-exchange-client"}
```

The fix was adding an audience mapper **to `kc-token-exchange-client` itself**, pointing at its
own client ID. Confirmed directly: a plain Client Credentials token for `kc-token-exchange-client`
*without* that mapper comes back with `"aud": "account"` only — never its own client ID. Keycloak
builds the exchanged token from the **requester's own scopes and mappers**, not the subject
token's `aud` list; the subject token's `aud` claim is checked, then discarded as a value source.

## Denial case: an audience the requester can't obtain

Asking for `audience=kc-dpop-client` instead — a client `kc-token-exchange-client` has no audience
mapper for — is rejected with `"Requested audience not available: kc-dpop-client"`, the same error
this chapter's own realm config hit mid-draft. No separate permission/policy object exists for
this: the requesting client's own obtainable audiences **are** the check, independent of anything
in the subject token.

## Gotchas

1. **The exchange *target* client needs its own audience mapper, naming itself** — easy to miss,
   since the subject token already lists the target in `aud` and that looks sufficient. It isn't:
   see above.
2. **The subject token's `aud` claim is about `kc-basics-client`'s own audience mapper, and only
   authorizes `kc-token-exchange-client` to *use* that subject token at all** — a confidential
   client calling `grant_type=token-exchange` must itself appear in the subject token's `aud`
   (or the subject token must have been issued to it directly). That's a separate, earlier gate
   from the `audience` parameter's own narrowing behavior above.
3. **`bob`, not `alice`, is the walkthrough's user** — same reason as
   [Chapter 04](../04-dpop/README.md): `kc-basics-client` carries `minimum.acr.value: silver` from
   Chapter 02's step-up flow, and a Direct Grant for `alice` would run into her OTP-conditional
   gold subflow. `bob` has no 2FA configured, so a plain Direct Grant succeeds cleanly.
