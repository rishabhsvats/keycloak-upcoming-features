# Chapter 04: DPoP

**DPoP (Demonstrating Proof-of-Possession)** became an officially supported, GA feature in
Keycloak 26.4.0 (RHBK 26.6 ships it, no feature flag needed). It binds an access (and, for public
clients, refresh) token to a key the client itself holds, so a token stolen in transit or logged
somewhere can't be replayed by another party the way a bearer token could: every request has to
come with a fresh proof signed by the same private key the token was issued against.

This chapter turns on **"Require DPoP bound tokens"** on a dedicated client, drives a Direct
Grant (password) login bound to a freshly generated EC P-256 key, and proves with curl that
UserInfo accepts the token only when it arrives with a matching DPoP proof — rejecting it as a
plain Bearer token, as a DPoP-scheme request with no proof at all, and when the proof is signed by
the wrong key.

## What's in the realm

- **`kc-dpop-client`**: a new public, Direct-Grant-only client (`realm-exports/kc-features-demo.json`)
  with `attributes.dpop.bound.access.tokens: "true"` — the realm-export equivalent of flipping
  "Require DPoP bound tokens" in the admin console's client Capability config. Every token this
  client's grants issue must be DPoP-bound; a token request without a valid proof is rejected
  outright.
- A **separate client**, not `kc-basics-client`: turning on `dpop.bound.access.tokens` is
  per-client, and flipping it on the shared basics client would break every earlier chapter's
  plain Direct Grant/browser logins, which don't send DPoP proofs.
- No change needed for `bob`/`alice`: this chapter logs in as **`bob`**, who has no OTP
  credential, so a single password grant is enough to isolate the DPoP behavior. (`alice`'s
  Direct Grant login hits Keycloak's built-in OTP-conditional execution from her Chapter 01
  credential, which is a distraction from what this chapter is about.)

## Building a DPoP proof JWT from curl + node

A DPoP proof is itself a signed JWT, so this chapter needs a small amount of crypto curl alone
can't do: generating an EC keypair, and ES256-signing a JWT whose header carries the *public* key.
[`make-dpop-proof.mjs`](make-dpop-proof.mjs) does exactly that and nothing else, using only
Node's built-in `crypto` module (no `npm install`):

- **First call** for a given keyfile path generates an EC P-256 keypair and caches it to disk
  (private key as PKCS8 PEM, public key as a JWK) so every proof built against that keyfile in
  the same demo run is bound to the same key — required, since the token endpoint and UserInfo
  calls must prove possession of the *same* key the token got bound to.
- Each call builds one proof: header `{"typ":"dpop+jwt","alg":"ES256","jwk":<public JWK>}`, payload
  `{"jti","htm","htu","iat"}` (plus `"ath"`, the base64url SHA-256 hash of the access token, when
  a token is passed in — required on every resource-access proof per the spec), signed with the
  cached private key. ES256 JWS signatures are the raw 64-byte IEEE P1363 (r‖s) encoding, not
  DER, which is why the script passes `dsaEncoding: "ieee-p1363"` to `crypto.sign` explicitly.

```
node make-dpop-proof.mjs <keyfile> <htm> <htu> [accessToken]
```

## Setup

```
podman-compose up -d
cd 04-dpop
./dpop-demo.sh
```

The script, against the running base stack:
1. Builds a proof for `POST <token-endpoint>`, sends it in a `DPoP` header alongside a normal
   Direct Grant (`grant_type=password`) request for `bob` against `kc-dpop-client`. The response's
   `token_type` comes back `DPoP` (not `Bearer`), and the access token's `cnf.jkt` claim is the
   JWK thumbprint of the key the proof was signed with.
2. Builds a fresh proof for `GET <userinfo-endpoint>` bound to that same access token's hash
   (`ath`), and calls UserInfo with `Authorization: DPoP <token>` + `DPoP: <proof>` — accepted.
3. Replays the same access token as a plain `Authorization: Bearer <token>`, no DPoP proof at all
   — rejected (401). Per spec, a DPoP-bound token must always be presented with the `DPoP` scheme.
4. Sends `Authorization: DPoP <token>` but omits the `DPoP` proof header entirely — rejected
   (401).
5. Builds a proof against the same `htm`/`htu`/`ath` but signed by a **different** keypair (one
   Keycloak never saw at token-issuance time) — rejected (401): proof of possession fails even
   though the proof JWT itself is well-formed.

### Sample output

```
=== 1. Token request bound to a fresh client-held key ===
token_type: DPoP
access token's cnf.jkt (thumbprint of the bound key): DRS4lvre6cvIpjuqk9NVmNREt0p8_2dYhY3Mobrt9V4

=== 2. UserInfo with the Authorization: DPoP scheme + a fresh matching proof ===
{"sub":"...","name":"Bob User","preferred_username":"bob","given_name":"Bob","family_name":"User"}
HTTP 200

=== 3. Same token replayed as plain Bearer (no DPoP proof at all) -> rejected ===

HTTP 401

=== 4. Authorization: DPoP scheme but the DPoP proof header is missing -> rejected ===

HTTP 401

=== 5. Proof signed by a DIFFERENT key than the one the token is bound to -> rejected ===

HTTP 401
```

## See it live: a real-world attacker-replay demo app

[`app/`](app/) is a small Express app that makes the "why" of DPoP concrete: it holds its own
private key in memory (the way a real client would), and shows what happens when an attacker gets
hold of the raw access token string — off a proxy log, say — but never had access to that key.

```
podman-compose up -d
cd 04-dpop/app
npm install
npm start
```

Then open `http://localhost:4002` in a browser:
1. **Log in as bob** — the app generates an EC key pair, runs the same Direct Grant + DPoP proof
   flow as `dpop-demo.sh`, and stores the private key only in its own session (never sent anywhere).
2. **Profile (legit)** — the app calls UserInfo with a fresh proof signed by that same key →
   accepted.
3. **Simulate an attacker replaying the stolen access token** — using *only* the captured access
   token string (no private key), the attacker tries (a) replaying it as a plain bearer token, and
   (b) generating their own key pair and attaching a well-formed-but-wrong-key DPoP proof. Both are
   rejected (401): the stolen token alone is worthless without the key it was bound to at issuance.

## Scope note

This chapter sticks to the Direct Grant flow and UserInfo, the simplest surface to demonstrate
proof-of-possession on with curl. DPoP also extends to the authorization-code flow, refresh-token
binding (public clients bind both access *and* refresh tokens; confidential clients only the
access token, since client authentication already secures the refresh request), token exchange,
and Keycloak's own Admin/Account REST APIs — but it is explicitly **not** supported for the
implicit/hybrid flows, which issue tokens in the front channel. Those additional surfaces don't
change the core proof-of-possession mechanics shown here, so they're left as documentation rather
than additional walkthrough steps.
