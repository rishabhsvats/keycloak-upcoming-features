// Demonstrates Keycloak 26's Passkeys feature end-to-end against the base stack,
// using a Chrome DevTools Protocol virtual WebAuthn authenticator instead of real
// hardware (there's no way to do WebAuthn ceremonies over plain curl - the browser
// APIs are the only interface to them).
import { chromium } from 'playwright';
import { freshTotp } from './totp.mjs';

const REALM = 'kc-features-demo';
const BASE = 'http://localhost:8080';
const ACCOUNT_URL = `${BASE}/realms/${REALM}/account/`;
const OTP_SECRET = 'BX3YRJ22AMR6RR2S'; // matches realm-exports/kc-features-demo.json alice credential

async function step(label, fn) {
  process.stdout.write(`\n=== ${label} ===\n`);
  await fn();
}

const browser = await chromium.launch();
const page = await browser.newPage();
const client = await page.context().newCDPSession(page);

await step('Add a virtual WebAuthn authenticator (stand-in for a real passkey device)', async () => {
  await client.send('WebAuthn.enable');
  const { authenticatorId } = await client.send('WebAuthn.addVirtualAuthenticator', {
    options: {
      protocol: 'ctap2',
      transport: 'internal',
      hasResidentKey: true,
      hasUserVerification: true,
      isUserVerified: true,
      automaticPresenceSimulation: true,
    },
  });
  console.log('virtual authenticator id:', authenticatorId);
});

await step('Baseline login: password + OTP both required (no passkey registered yet)', async () => {
  await page.goto(ACCOUNT_URL);
  await page.fill('#username', 'alice');
  await page.fill('#password', 'alice-password');
  await page.click('#kc-login');
  await page.waitForSelector('#otp', { timeout: 10_000 });
  await page.fill('#otp', await freshTotp(OTP_SECRET));
  await page.click('#kc-login');
  await page.waitForURL(`${ACCOUNT_URL}**`, { timeout: 10_000 });
  console.log('Logged in with password + OTP. Landed on:', page.url());
});

await step('Register a passkey for alice via the Account Console "Signing in" page', async () => {
  await page.waitForLoadState('networkidle');
  // Click through the SPA's own nav (clicking its <Link> triggers React
  // Router's client-side navigation) rather than setting location.hash
  // directly, which the account console's router doesn't react to.
  await page.click('text=Account security');
  await page.click('text=Signing in');
  await page.waitForSelector('text=Passkey', { timeout: 10_000 });
  // "Set up Passkey" opens a confirmation page first; "Register" there is
  // what actually triggers navigator.credentials.create().
  await page.click('button:has-text("Set up Passkey")');
  await page.waitForSelector('button:has-text("Register")', { timeout: 10_000 });
  await page.click('button:has-text("Register")');
  // The virtual authenticator answers the WebAuthn dialog automatically
  // (automaticPresenceSimulation) - no real hardware interaction needed.
  await page.waitForSelector('text=Passkey (Default Label)', { timeout: 10_000 });
  console.log('Passkey registered for alice.');
});

let sawOtpAfterLogout = false;
page.on('framenavigated', async (frame) => {
  if (frame === page.mainFrame() && frame.url().includes('login-actions')) {
    if (await page.locator('#otp').isVisible().catch(() => false)) sawOtpAfterLogout = true;
  }
});

await step('Log out', async () => {
  // Without an id_token_hint, Keycloak's logout endpoint shows a confirmation
  // page first; its confirm control is an <input type=submit id=kc-logout>,
  // not a <button>, so a text locator won't match it.
  await page.goto(`${BASE}/realms/${REALM}/protocol/openid-connect/logout?post_logout_redirect_uri=${encodeURIComponent(ACCOUNT_URL)}&client_id=account-console`);
  await page.click('#kc-logout');
  await page.waitForTimeout(2000);
  console.log('Logged out.');
});

await step('Log back in: the browser auto-signs in via the registered passkey, 2FA skipped', async () => {
  // With a passkey already registered and the virtual authenticator's
  // automatic presence simulation on, the login page's conditional UI
  // (autofill) completes the whole login silently - no button click needed.
  await page.goto(ACCOUNT_URL);
  const authButton = page.locator('#authenticateWebAuthnButton');
  if (await authButton.isVisible({ timeout: 5_000 }).catch(() => false)) {
    console.log('Conditional UI did not auto-complete; clicking "Sign in with Passkey" explicitly.');
    await authButton.click();
  }
  await page.waitForURL(`${ACCOUNT_URL}**`, { timeout: 10_000 });
  console.log('Logged in via passkey. Landed on:', page.url());
  console.log(sawOtpAfterLogout ? 'UNEXPECTED: OTP form was shown.' : 'OTP form was never shown - 2FA correctly skipped.');
});

await browser.close();
