# Chapter 02 demo app: a small bank-like app with step-up

A minimal Node/Express app showing step-up authentication in a realistic shape: one low-value
page that's fine behind a password, one high-value page that demands a fresh second factor.

## Routes

- `GET /` — landing page; links to `/login` if not signed in.
- `GET /login` — starts an authorization-code + PKCE login against `kc-basics-client`.
  Accepts `?acr=<value>` (requests that ACR via `acr_values`) and `?returnTo=<path>` (where to
  land after a successful callback).
- `GET /callback` — OIDC redirect target: exchanges the code for tokens, verifies the ID token's
  signature against the realm's JWKS (`jose`'s `createRemoteJWKSet`), checks `nonce`, and stores
  `{ username, acr }` in a server-side session (`express-session`, in-memory store — demo only).
- `GET /profile` — requires login; shows the current session's `acr`. Never checks for "gold" —
  this is the "silver is enough" page.
- `GET /wire-transfer` — requires login; if `session.user.acr !== "gold"`, redirects to
  `/login?acr=gold&returnTo=/wire-transfer` to force a step-up before rendering anything.
- `GET /logout` — destroys the local session and redirects through Keycloak's end-session endpoint.

## Run it

```
# from the repo root, with the base stack already up (podman-compose up -d)
cd 02-step-up-authentication/app
npm install
npm start
```

Then open http://localhost:4001/.

## Recovery codes as a real-world OTP fallback (Chapter 03)

This app needs no code changes to pick up [Chapter 03: Recovery codes](../../03-recovery-codes/README.md):
it already redirects into Keycloak's hosted login for any gold-ACR requirement, and that login
already offers Recovery Authentication Code as an ALTERNATIVE to OTP (wired into the
`browser-step-up gold` subflow in Chapter 03's realm export change). See
[Chapter 03's "See it live in the Chapter 02 demo app"](../../03-recovery-codes/README.md#see-it-live-in-the-chapter-02-demo-app)
for a click-through walkthrough — alice logs in here, visits `/wire-transfer`, gets bounced into
the gold-ACR step-up, and — simulating a lost authenticator app — picks "Try Another Way" →
"Recovery Authentication Code" instead of OTP. The app logs each step to the console
(`[login]`, `[callback]`, `[wire-transfer]`, ...) as you click through.

## Notes

- Session cookie secret and the in-memory session store are hardcoded/ephemeral — fine for a
  local demo, not for anything else.
- `kc-basics-client`'s `redirectUris` includes `http://localhost:4001/callback` and its
  `defaultClientScopes` includes `profile` (for `preferred_username`) specifically to support
  this app — see the chapter's main `README.md` "What's in the realm" section.
- No client secret is used — `kc-basics-client` is a public client, so the app relies on PKCE
  (`S256`) instead, exactly like the curl walkthrough's `step-up-demo.sh`.
