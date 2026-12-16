// A small "bank-like" app that demonstrates *why* step-up authentication matters:
// viewing your profile is a low-value action (password alone, ACR "silver" is
// enough); viewing/changing wire-transfer settings is high-value and demands a
// fresh second factor (ACR "gold"), even if you're already logged in.
import crypto from 'node:crypto';
import express from 'express';
import session from 'express-session';
import { jwtVerify, createRemoteJWKSet } from 'jose';

const REALM = 'kc-features-demo';
const KEYCLOAK_BASE = 'http://localhost:8080';
const ISSUER = `${KEYCLOAK_BASE}/realms/${REALM}`;
const CLIENT_ID = 'kc-basics-client';
const APP_BASE = 'http://localhost:4001';
const REDIRECT_URI = `${APP_BASE}/callback`;

const JWKS = createRemoteJWKSet(new URL(`${ISSUER}/protocol/openid-connect/certs`));

function base64url(buf) {
  return buf.toString('base64').replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
}

function pkcePair() {
  const verifier = base64url(crypto.randomBytes(32));
  const challenge = base64url(crypto.createHash('sha256').update(verifier).digest());
  return { verifier, challenge };
}

const app = express();
app.use(
  session({
    secret: 'demo-only-not-for-production',
    resave: false,
    saveUninitialized: false,
  }),
);

function layout(title, body) {
  return `<!doctype html>
<html><head><meta charset="utf-8"><title>${title}</title>
<style>
  body { font-family: system-ui, sans-serif; max-width: 640px; margin: 3rem auto; color: #1a1a1a; }
  nav a { margin-right: 1rem; }
  .card { border: 1px solid #ddd; border-radius: 8px; padding: 1.5rem; margin-top: 1rem; }
  .badge { display: inline-block; padding: 0.15rem 0.6rem; border-radius: 999px; font-size: 0.85rem; }
  .badge.silver { background: #e5e5e5; }
  .badge.gold { background: #fde68a; }
  button, .btn { background: #1d4ed8; color: white; border: none; padding: 0.5rem 1rem; border-radius: 6px; text-decoration: none; display: inline-block; cursor: pointer; }
</style>
</head><body>
<nav><a href="/">Home</a><a href="/profile">Profile</a><a href="/wire-transfer">Wire transfer settings</a><a href="/logout">Log out</a></nav>
<h1>${title}</h1>
${body}
</body></html>`;
}

app.get('/', (req, res) => {
  if (req.session.user) {
    console.log(`[home] already signed in as ${req.session.user.username} (acr=${req.session.user.acr}) - redirecting to /profile`);
    return res.redirect('/profile');
  }
  console.log('[home] not signed in - showing the "Log in" link');
  res.send(
    layout(
      'Step-up authentication demo',
      `<p>A small bank-like app: viewing your profile only needs a password (ACR <b>silver</b>).
       Viewing or changing wire-transfer settings is a higher-value action and demands a fresh
       second factor (ACR <b>gold</b>), even if you're already logged in.</p>
       <a class="btn" href="/login">Log in</a>`,
    ),
  );
});

// Kicks off (or re-triggers) a browser login against kc-basics-client.
// ?acr=gold is how a protected route demands step-up; ?returnTo is where to
// land afterwards.
app.get('/login', (req, res) => {
  const { verifier, challenge } = pkcePair();
  const state = base64url(crypto.randomBytes(16));
  const nonce = base64url(crypto.randomBytes(16));
  const returnTo = typeof req.query.returnTo === 'string' ? req.query.returnTo : '/profile';
  const acr = typeof req.query.acr === 'string' ? req.query.acr : undefined;

  req.session.pending = { verifier, state, nonce, returnTo, acr };
  console.log(`[login] starting authorization-code+PKCE login${acr ? ` requesting acr_values=${acr}` : ' (no acr requested)'}, returnTo=${returnTo}`);
  console.log('[login] redirecting the browser to Keycloak\'s hosted login page - watch your browser now');

  const url = new URL(`${ISSUER}/protocol/openid-connect/auth`);
  url.searchParams.set('client_id', CLIENT_ID);
  url.searchParams.set('response_type', 'code');
  url.searchParams.set('redirect_uri', REDIRECT_URI);
  url.searchParams.set('scope', 'openid acr profile');
  url.searchParams.set('state', state);
  url.searchParams.set('nonce', nonce);
  url.searchParams.set('code_challenge', challenge);
  url.searchParams.set('code_challenge_method', 'S256');
  if (acr) url.searchParams.set('acr_values', acr);

  res.redirect(url.toString());
});

app.get('/callback', async (req, res) => {
  console.log('[callback] Keycloak redirected back with an authorization code - exchanging it for tokens');
  const pending = req.session.pending;
  if (!pending || req.query.state !== pending.state) {
    return res.status(400).send('Missing or mismatched state - start again at /login');
  }

  const tokenRes = await fetch(`${ISSUER}/protocol/openid-connect/token`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
    body: new URLSearchParams({
      grant_type: 'authorization_code',
      client_id: CLIENT_ID,
      code: req.query.code,
      redirect_uri: REDIRECT_URI,
      code_verifier: pending.verifier,
    }),
  });
  if (!tokenRes.ok) {
    return res.status(502).send(`Token exchange failed: ${await tokenRes.text()}`);
  }
  const tokens = await tokenRes.json();

  const { payload: idClaims } = await jwtVerify(tokens.id_token, JWKS, { issuer: ISSUER, audience: CLIENT_ID });
  if (idClaims.nonce !== pending.nonce) {
    return res.status(400).send('Nonce mismatch');
  }

  req.session.user = {
    username: idClaims.preferred_username,
    acr: idClaims.acr,
    authTime: idClaims.auth_time,
  };
  const returnTo = pending.returnTo;
  delete req.session.pending;
  console.log(`[callback] logged in as ${req.session.user.username}, acr=${req.session.user.acr}, returnTo=${returnTo}`);
  res.redirect(returnTo);
});

function requireLogin(req, res, next) {
  if (!req.session.user) return res.redirect(`/login?returnTo=${encodeURIComponent(req.originalUrl)}`);
  next();
}

// Low-value action: anything reaching this point already satisfied "silver"
// (kc-basics-client's minimum.acr.value), so no extra check is needed here.
app.get('/profile', requireLogin, (req, res) => {
  const { username, acr } = req.session.user;
  console.log(`[profile] rendering profile for ${username} (session acr=${acr}) - no step-up required for this page`);
  res.send(
    layout(
      'Your profile',
      `<div class="card">
         <p>Username: <b>${username}</b></p>
         <p>Current session ACR: <span class="badge ${acr}">${acr}</span></p>
         <p>Viewing your profile only required a password - this page never checks for "gold".</p>
       </div>
       <p><a class="btn" href="/wire-transfer">Try the high-value action &rarr;</a></p>`,
    ),
  );
});

// High-value action: requires ACR "gold", fresh every time (the realm's
// "gold" LoA condition is configured with max-age=0), regardless of how
// long the SSO session has already been alive at "silver".
app.get('/wire-transfer', requireLogin, (req, res) => {
  if (req.session.user.acr !== 'gold') {
    console.log(`[wire-transfer] session acr=${req.session.user.acr}, not gold - forcing a step-up before showing this page`);
    return res.redirect(`/login?acr=gold&returnTo=${encodeURIComponent('/wire-transfer')}`);
  }
  console.log(`[wire-transfer] session acr=gold - step-up already satisfied, rendering the page`);
  res.send(
    layout(
      'Wire transfer settings',
      `<div class="card">
         <p>Session ACR: <span class="badge gold">gold</span></p>
         <p>You passed a fresh second-factor check (OTP, or a Recovery Authentication Code if
         you couldn't reach your authenticator) to reach this page.
         Beneficiary account: <b>**** 4821</b></p>
         <p>In a real app, this is where you'd add/change a beneficiary or move money.</p>
       </div>`,
    ),
  );
});

app.get('/logout', (req, res) => {
  console.log(`[logout] destroying local session and redirecting through Keycloak's end-session endpoint`);
  const postLogout = APP_BASE;
  req.session.destroy(() => {
    const url = new URL(`${ISSUER}/protocol/openid-connect/logout`);
    url.searchParams.set('post_logout_redirect_uri', postLogout);
    url.searchParams.set('client_id', CLIENT_ID);
    res.redirect(url.toString());
  });
});

const PORT = 4001;
app.listen(PORT, () => console.log(`Step-up demo app listening on ${APP_BASE}`));
