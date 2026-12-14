# Chapter 01: Passkeys

Keycloak 26.3 integrated **Passkeys** into the default login form: a realm-level "Enable
Passkeys" switch adds conditional (autofill) and modal WebAuthn UI to the normal
username/password page, so a registered passkey can log a user in without typing a
password. Keycloak 26.4 added the **Condition - credential** authenticator, wired into the
default browser flow by default, which skips 2FA (OTP) whenever the primary credential used
to log in was a passkey.

There's no way to drive a WebAuthn ceremony over plain curl — `navigator.credentials.create()`
/ `.get()` are browser APIs with no HTTP equivalent. This chapter uses a headless Chromium
browser (via Playwright) with a Chrome DevTools Protocol **virtual WebAuthn authenticator**
standing in for a real passkey device/platform authenticator, so the whole flow — register a
passkey, then log in with it instead of password + OTP — can be scripted and verified without
any real hardware.

## WebAuthn vs. passkeys

WebAuthn is the W3C protocol/API (`navigator.credentials.create()` / `.get()`) for public-key
authentication in browsers — how a relying party (Keycloak) and an authenticator exchange
challenges and signed assertions. It says nothing by itself about discoverability or syncing.

A **passkey** is a specific way of using WebAuthn: a credential that is **discoverable/resident**
(stored on the authenticator, so the browser can offer "which account?" without the site asking
for a username first — this is what powers autofill/conditional UI) and typically **synced**
across a user's devices via a platform account (iCloud Keychain, Google Password Manager, etc.).

So every passkey ceremony is a WebAuthn ceremony, but not every WebAuthn credential is a passkey.
Keycloak's older, non-passwordless WebAuthn policy lets you register a non-resident,
single-device WebAuthn credential (e.g. a security key as a *second factor* alongside a
password) — that's WebAuthn, but not a passkey. This chapter's realm config sets
`RequireResidentKey: "Yes"` and uses the `webAuthnPolicyPasswordless*` attributes specifically —
that resident-key + passwordless combination is what makes the credential a passkey, and it's
why the login page can offer it via autofill without the user typing a username first.

## What's in the realm

- `webAuthnPolicyPasswordless*` realm attributes (`realm-exports/kc-features-demo.json`): `RpId: "localhost"`, `PasswordlessPasskeysEnabled: true`, `RequireResidentKey: "Yes"` (passkeys are discoverable/resident credentials), `UserVerificationRequirement: "required"`. This is exactly what the admin console's **Authentication → Policies → WebAuthn Passwordless Policy → Enable Passkeys** switch sets — the REST field behind that toggle is `webAuthnPolicyPasswordlessPasskeysEnabled`.
- `alice` has a baseline **OTP credential** pre-provisioned (secret `BX3YRJ22AMR6RR2S`) so the chapter can show password+OTP being required *before* a passkey exists, then show OTP being skipped *after* one is registered.
- The `Condition - credential` authenticator in the default `browser` flow is already present out of the box in Keycloak 26.6 — no flow edits needed. Checked via `GET /admin/realms/{realm}/authentication/flows/browser/executions`: it's `REQUIRED`, provider `conditional-credential`, configured with `"credentials": "webauthn-passwordless"`.
- The `webauthn-register-passwordless` required action (alias) is enabled by default — this is what the Account Console's "Set up Passkey" button triggers.

## A fact worth knowing: how Keycloak stores an OTP secret

Keycloak stores an OTP credential's `secretData.value` as the **raw UTF-8 bytes used directly
as the HMAC key** — it is *not* base32-decoded before use. Base32 only comes into play when
*presenting* a secret to an authenticator app (QR code / `otpauth://` URI). `totp.mjs` in this
chapter computes codes against the raw secret string for exactly this reason; a generator that
base32-decodes the secret first (the usual approach, correct for real authenticator apps) will
compute the wrong code against a secret seeded directly via realm import.

## Setup

```
podman-compose up -d
cd 01-passkeys && npm install && npx playwright install chromium
npm run demo
```

The script (`passkey-demo.mjs`) does, against the running base stack:

1. Adds a CDP virtual WebAuthn authenticator (`internal` transport, resident keys, automatic presence simulation — it answers WebAuthn prompts the way a real passkey device/Touch ID would, without a human).
2. Logs in as `alice` with password + OTP (the baseline — no passkey registered yet).
3. Registers a passkey via the Account Console's **Account security → Signing in → Set up Passkey** flow.
4. Logs out.
5. Navigates back to the login page. With a passkey now registered, the browser's **conditional UI** (autofill) silently completes the login via the passkey the moment the page loads — no button click, no OTP prompt. (If a browser doesn't auto-complete this, the script falls back to clicking the page's explicit "Sign in with Passkey" button.)

Expected final output:
```
Logged in via passkey. Landed on: http://localhost:8080/realms/kc-features-demo/account/
OTP form was never shown - 2FA correctly skipped.
```

## Trying it yourself in a real browser

`npm run demo` proves the flow end-to-end, but the CDP virtual authenticator answers WebAuthn
prompts automatically — you never see an actual passkey UI. To get the real feel of it (Touch
ID / Windows Hello / a hardware security key), do the same flow manually in your own browser
against the running stack.

1. **Log in with password + OTP (baseline, no passkey yet).**
   Open http://localhost:8080/realms/kc-features-demo/account/ and log in as `alice` /
   `alice-password`. You'll be prompted for an OTP code. Generate one from the chapter folder:
   ```
   cd 01-passkeys
   node --input-type=module -e "
   import { totp } from './totp.mjs';
   console.log(totp('BX3YRJ22AMR6RR2S'));
   "
   ```
   Codes rotate every 30 seconds — if the form rejects it, re-run the command for a fresh one
   and submit it quickly.

2. **Register a passkey.**
   Once in the Account Console, go to **Account security → Signing in** and click
   **Set up Passkey**. Your browser/OS will show its real passkey prompt here (Touch ID,
   Windows Hello, or a security key tap) — this is the part the scripted demo skips.

3. **Log out**, then navigate back to
   http://localhost:8080/realms/kc-features-demo/account/.

4. **Log back in with the passkey.** With a passkey registered, the login page's conditional
   UI (autofill) may offer it as soon as you focus the username field, or you'll see an
   explicit "Sign in with a passkey" button. Confirm with Touch ID / Windows Hello / your
   security key — no password, no OTP prompt.

## Two things that will break this if you're adapting the base realm

These two bugs cost most of the time building this chapter, so they're worth calling out:

1. **Don't define a custom top-level `clientScopes` list in the realm export** unless you list *every* scope Keycloak would otherwise auto-create (`profile`, `email`, `web-origins`, `acr`, `microprofile-jwt`, etc.). Declaring your own `clientScopes` array (even just to customize `roles`) suppresses Keycloak's normal default-scope auto-creation for the *whole realm*, including for built-in clients like `account-console` — which then gets empty `defaultClientScopes`/`optionalClientScopes` and can't get a working token. This repo's base realm now leaves `clientScopes` out entirely and lets Keycloak manage the standard set.
2. **Every imported user needs `default-roles-<realm>` in its `realmRoles` list.** Keycloak auto-creates the `default-roles-<realm>` composite role (which composites in `account:view-profile` / `account:manage-account`, `offline_access`, `uma_authorization`), but unlike the admin console/API user-creation path, realm-JSON user import does **not** auto-assign it to users you define — you must list it explicitly, or the Account Console's own REST calls 401 for that user.
