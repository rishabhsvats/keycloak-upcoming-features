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

## Two things that will break this if you're adapting the base realm

These two bugs cost most of the time building this chapter, so they're worth calling out:

1. **Don't define a custom top-level `clientScopes` list in the realm export** unless you list *every* scope Keycloak would otherwise auto-create (`profile`, `email`, `web-origins`, `acr`, `microprofile-jwt`, etc.). Declaring your own `clientScopes` array (even just to customize `roles`) suppresses Keycloak's normal default-scope auto-creation for the *whole realm*, including for built-in clients like `account-console` — which then gets empty `defaultClientScopes`/`optionalClientScopes` and can't get a working token. This repo's base realm now leaves `clientScopes` out entirely and lets Keycloak manage the standard set.
2. **Every imported user needs `default-roles-<realm>` in its `realmRoles` list.** Keycloak auto-creates the `default-roles-<realm>` composite role (which composites in `account:view-profile` / `account:manage-account`, `offline_access`, `uma_authorization`), but unlike the admin console/API user-creation path, realm-JSON user import does **not** auto-assign it to users you define — you must list it explicitly, or the Account Console's own REST calls 401 for that user.
