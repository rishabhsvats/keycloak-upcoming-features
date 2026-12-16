# Chapter 03: Recovery codes

**Recovery Authentication Codes** have been a GA, fully-supported second factor in Keycloak
since 26.3.0 (RHBK 26.6 ships it, no feature flag needed) — a backup credential for when a
user's primary 2FA device (OTP authenticator, passkey) isn't available. A user configures the
feature once and gets twelve single-use codes; each login consumes the next one in sequence,
and a consumed code can never be reused.

This chapter wires Recovery Authentication Codes into the `browser-step-up` flow built in
[Chapter 02](../02-step-up-authentication/README.md) as an **ALTERNATIVE** to OTP inside the
"gold" subflow, generates a set of codes for `alice`, and proves with curl that a recovery
code satisfies the gold ACR just like OTP would — and that a used code is rejected on reuse.

## What's in the realm

- **`browser-step-up gold` subflow**: the OTP Form execution changes from `REQUIRED` to
  `ALTERNATIVE`, and a new `auth-recovery-authn-code-form` execution (provider ID
  `auth-recovery-authn-code-form`) is added alongside it, also `ALTERNATIVE`. The
  `conditional-level-of-authentication` gate above both stays `REQUIRED` — the choice is only
  about *which* second factor satisfies "gold" once that gate has already been passed.
- **`CONFIGURE_RECOVERY_AUTHN_CODES`** required action: already registered and enabled by
  default in a stock realm (it isn't a preview feature), so no realm-export change was needed
  for it — only the browser-step-up flow wiring above.
- `alice`'s recovery-codes credential itself is **not** pre-seeded in the realm export (unlike
  her OTP secret in Chapter 01): a credential of this type stores twelve individually-hashed
  codes, generated server-side, so it can't be authored by hand the way a plaintext TOTP secret
  can. Instead the walkthrough script sets `CONFIGURE_RECOVERY_AUTHN_CODES` as a pending required
  action on her account via the admin API and drives the real setup flow to capture a fresh set
  of codes every time it runs.

## Why ALTERNATIVE, not a separate path

Making OTP and the recovery-code form `ALTERNATIVE`s of each other inside the same "gold"
subflow (rather than, say, a standalone recovery-only flow) matches how Keycloak expects this
credential to be used in practice: a backup for *whichever* 2FA method a client's flow already
demands, selected at login time via "Try Another Way", not a separate authentication tier.

## Setup

```
podman-compose up -d
cd 03-recovery-codes
./recovery-codes-demo.sh
```

The script, against the running base stack:
1. Uses the admin API to set `CONFIGURE_RECOVERY_AUTHN_CODES` as a required action on `alice`,
   then drives a plain login to complete it — Keycloak generates the 12 codes server-side and
   returns them embedded in the setup page's hidden fields; the script scrapes and prints them,
   then POSTs the confirmation to save the credential.
2. Starts a browser (authorization code) login with `acr_values=gold` — the same gold ACR used
   in Chapter 02. After the password step, Keycloak defaults to the OTP form; the script submits
   `tryAnotherWay=on`, picks the "Recovery Authentication Code" option from the resulting
   credential-choice page, and submits recovery code #1. It exchanges the resulting authorization
   code for tokens and decodes the `acr` claim — `gold`, same as an OTP-based login.
3. Repeats the whole gold login, but resubmits the already-consumed code #1. Keycloak rejects it
   ("Invalid recovery authentication code") and re-prompts for code #2, proving codes are
   single-use and consumed in order.

### Sample output

```
=== 0. Admin: force alice through Configure Recovery Codes, and ensure the realm's
    browser-step-up 'gold' subflow offers Recovery Code Form as an OTP alternative ===
Generated 12 recovery codes for alice:
     1	RINZYJABD89B
     2	17KY2VLRQYZQ
     ...
    12	AXVV3ENNBBSE
>>> Recovery codes credential saved

=== 1. Login requesting acr_values=gold, choosing Recovery Authentication Code over OTP ===
Server prompts for: Recovery code #1
Submitted code #1 (RINZYJABD89B) -> id_token acr claim: gold

=== 2. Second gold login, reusing the now-consumed code #1 ===
Server prompts for: Recovery code #2
Replaying code #1 (RINZYJABD89B) -> Invalid recovery authentication code
```

Note step 2's "Server prompts for: Recovery code #2" — Keycloak had already advanced past code
#1 by the time of the replay attempt (it was consumed in step 1), so the form it lands on is
already asking for the *next* code; submitting the stale code #1 against it is what produces the
rejection.

## See it live in the Chapter 02 demo app

[Chapter 02's demo app](../02-step-up-authentication/app/README.md) needs no code changes to pick
up recovery codes: it just redirects into Keycloak's hosted login whenever its `/wire-transfer`
page demands a fresh gold ACR, and that hosted login already offers Recovery Authentication Code
as an ALTERNATIVE to OTP (see "What's in the realm" above). Click through it yourself in a real
browser:

### 0. Start everything

```
podman-compose up -d
cd 02-step-up-authentication/app
npm install
npm start
```

Keep this terminal open — the app logs each step (`[login]`, `[callback]`, `[wire-transfer]`, ...)
as you click through below, so you can watch what the app is doing alongside what you see in the
browser.

### 1. Set up recovery codes for alice (one-time, self-service)

1. Open the **Account Console**: http://localhost:8080/realms/kc-features-demo/account/
2. Sign in as `alice` / `alice-password`.
3. Go to **Account security → Signing in**, find **Recovery authentication codes**, and click
   **Set up recovery authentication codes**.
4. Keycloak generates 12 codes on screen. **Write down code #1** (you'll use it below), check the
   confirmation box, and click **Save**.

### 2. Trigger the step-up and use a recovery code instead of OTP

5. Open the app: http://localhost:4001/
6. Click **Log in**, sign in as `alice` / `alice-password`. You land on **Your profile** —
   session ACR `silver`, no second factor needed yet.
7. Click **Try the high-value action →** (wire transfer). The app sends you back through Keycloak
   requesting ACR `gold`; since alice already has an OTP credential (from Chapter 01), Keycloak
   shows the **one-time code** form first.
8. Instead of entering an OTP, click **Try Another Way**, then pick
   **Recovery Authentication Code**.
9. Enter the code #1 you wrote down in step 4, and click **Sign In**.
10. You land back on the app's **Wire transfer settings** page with session ACR **gold** — proving
    the recovery code satisfied the same step-up an OTP would have.

### 3. Prove a used code is rejected

11. Click **Log out**, then repeat steps 6–8 to get back to the recovery-code prompt.
12. This time, enter **the same code #1 again**. Keycloak shows **"Invalid recovery authentication
    code"** and re-prompts for **code #2** — codes are consumed in order and can't be reused.
13. Enter code #2 to finish and reach the wire-transfer page again.

## Gotchas

- The generated-codes setup page round-trips the actual codes, `generatedAt` timestamp, and
  `userLabel` back to the server as hidden form fields on "Complete setup" — Keycloak doesn't
  store anything until that confirmation POST, so scraping the codes from the GET response and
  then not re-submitting them loses the credential entirely.
- `<form>` attribute order (`id` vs `action` vs `class`) isn't consistent across Keycloak's login
  templates, so the script locates a form by its `id` first and then searches that tag's text for
  `action=`, rather than anchoring a single regex to a fixed attribute order.
- Running the script again regenerates and overwrites alice's recovery-codes credential (new set
  of 12), so it's safe to re-run from a clean base stack or on top of a previous run.
