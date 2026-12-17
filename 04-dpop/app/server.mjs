// A small app demonstrating *why* DPoP matters: it logs in holding a private
// key, and every API call it makes proves possession of that key. An
// "attacker" who steals the raw access token string (e.g. by reading a log or
// a proxy capture) still can't use it, because they don't hold the key it's
// bound to.
import express from 'express';
import session from 'express-session';
import { generateKeypair, buildProof } from './dpop.mjs';

const REALM = 'kc-features-demo';
const KEYCLOAK_BASE = 'http://localhost:8080';
const ISSUER = `${KEYCLOAK_BASE}/realms/${REALM}`;
const TOKEN_URL = `${ISSUER}/protocol/openid-connect/token`;
const USERINFO_URL = `${ISSUER}/protocol/openid-connect/userinfo`;
const CLIENT_ID = 'kc-dpop-client';
const APP_BASE = 'http://localhost:4002';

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
  body { font-family: system-ui, sans-serif; max-width: 680px; margin: 3rem auto; color: #1a1a1a; }
  nav a { margin-right: 1rem; }
  .card { border: 1px solid #ddd; border-radius: 8px; padding: 1.5rem; margin-top: 1rem; }
  .ok { border-left: 4px solid #16a34a; }
  .fail { border-left: 4px solid #dc2626; }
  pre { background: #f5f5f5; padding: 0.75rem; border-radius: 6px; overflow-x: auto; white-space: pre-wrap; word-break: break-all; }
  button, .btn { background: #1d4ed8; color: white; border: none; padding: 0.5rem 1rem; border-radius: 6px; text-decoration: none; display: inline-block; cursor: pointer; }
  .btn.danger { background: #b91c1c; }
</style>
</head><body>
<nav><a href="/">Home</a><a href="/profile">Profile (legit)</a><a href="/attacker-replay">Attacker replay</a><a href="/logout">Log out</a></nav>
<h1>${title}</h1>
${body}
</body></html>`;
}

app.get('/', (req, res) => {
  if (req.session.user) {
    return res.send(
      layout('DPoP demo', `
        <p>Signed in as <strong>${req.session.user.username}</strong>, holding a client-side
        private key the access token is bound to (<code>cnf.jkt</code> =
        <code>${req.session.user.jkt}</code>).</p>
        <p><a class="btn" href="/profile">View profile (legit DPoP request)</a></p>
        <p><a class="btn danger" href="/attacker-replay">Simulate an attacker replaying the stolen access token</a></p>
      `),
    );
  }
  res.send(
    layout('DPoP demo', `
      <p>This app generates its own EC key pair on login, the way a real client would hold one in
      memory (or a hardware-backed keystore). The access token Keycloak issues is bound to that
      key via DPoP, so every request afterwards has to come with a fresh proof signed by it.</p>
      <form method="post" action="/login"><button type="submit">Log in as bob</button></form>
    `),
  );
});

app.post('/login', async (req, res) => {
  const keypair = generateKeypair();
  const tokenProof = buildProof(keypair, 'POST', TOKEN_URL);
  const tokenResp = await fetch(TOKEN_URL, {
    method: 'POST',
    headers: { 'Content-Type': 'application/x-www-form-urlencoded', DPoP: tokenProof },
    body: new URLSearchParams({
      grant_type: 'password',
      client_id: CLIENT_ID,
      username: 'bob',
      password: 'bob-password',
      scope: 'openid',
    }),
  });
  const tokenJson = await tokenResp.json();
  if (!tokenResp.ok) {
    return res.status(502).send(layout('Login failed', `<pre>${JSON.stringify(tokenJson, null, 2)}</pre>`));
  }
  const payload = JSON.parse(Buffer.from(tokenJson.access_token.split('.')[1], 'base64url').toString());
  req.session.user = {
    username: 'bob',
    accessToken: tokenJson.access_token,
    privateKeyPem: keypair.privateKeyPem,
    publicJwk: keypair.publicJwk,
    jkt: payload.cnf?.jkt ?? '(none)',
  };
  res.redirect('/');
});

app.get('/profile', async (req, res) => {
  if (!req.session.user) return res.redirect('/');
  const { accessToken, privateKeyPem, publicJwk } = req.session.user;
  const proof = buildProof({ privateKeyPem, publicJwk }, 'GET', USERINFO_URL, accessToken);
  const resp = await fetch(USERINFO_URL, {
    headers: { Authorization: `DPoP ${accessToken}`, DPoP: proof },
  });
  const body = await resp.text();
  res.send(
    layout('Legit request: proof signed with the bound key', `
      <div class="card ${resp.ok ? 'ok' : 'fail'}">
        <p>UserInfo called with <code>Authorization: DPoP &lt;token&gt;</code> and a fresh
        <code>DPoP</code> proof signed by the same key the token was issued to.</p>
        <p>HTTP ${resp.status}</p>
        <pre>${body}</pre>
      </div>
    `),
  );
});

app.get('/attacker-replay', async (req, res) => {
  if (!req.session.user) return res.redirect('/');
  const { accessToken } = req.session.user;

  // The attacker captured the raw access token string (e.g. from a proxy log)
  // but never had access to the app's private key, so they can't produce a
  // valid proof for it. Two attempts, both using nothing but the stolen
  // token string:
  const bearerResp = await fetch(USERINFO_URL, { headers: { Authorization: `Bearer ${accessToken}` } });
  const bearerBody = await bearerResp.text();

  const attackerKeypair = generateKeypair(); // the attacker's own key -- not the one the token is bound to
  const forgedProof = buildProof(attackerKeypair, 'GET', USERINFO_URL, accessToken);
  const forgedResp = await fetch(USERINFO_URL, {
    headers: { Authorization: `DPoP ${accessToken}`, DPoP: forgedProof },
  });
  const forgedBody = await forgedResp.text();

  res.send(
    layout('Attacker replay: stolen token, no private key', `
      <p>The attacker only has the <strong>access token string</strong> captured off the wire. They
      don't have the app's private key, so they can't produce a proof it would be accepted with.</p>
      <div class="card ${bearerResp.ok ? 'ok' : 'fail'}">
        <p><strong>Attempt 1</strong>: replay it as a plain bearer token (what would have worked
        before DPoP).</p>
        <p>HTTP ${bearerResp.status}</p>
        <pre>${bearerBody || '(empty body)'}</pre>
      </div>
      <div class="card ${forgedResp.ok ? 'ok' : 'fail'}">
        <p><strong>Attempt 2</strong>: generate their own key pair and attach a well-formed DPoP
        proof signed by it — a valid proof, just the <em>wrong</em> key.</p>
        <p>HTTP ${forgedResp.status}</p>
        <pre>${forgedBody || '(empty body)'}</pre>
      </div>
      <p>Both fail: the token is only ever usable together with the private key it was bound to at
      issuance, which never left this app.</p>
    `),
  );
});

app.get('/logout', (req, res) => {
  req.session.destroy(() => res.redirect('/'));
});

app.listen(4002, () => console.log(`DPoP demo app listening on ${APP_BASE}`));
