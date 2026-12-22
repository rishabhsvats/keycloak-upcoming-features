#!/usr/bin/env node
// Builds a private_key_jwt client assertion (RFC 7523) using only Node's
// built-in crypto -- no npm dependencies. Signs with the fixed ES256 keypair
// whose public JWK is baked into kc-fapi2-client's jwks.string attribute in
// the realm export, so the signature always verifies against what the realm
// already trusts.
//
// Usage: node make-client-assertion.mjs <keyfile> <issuerUrl> [--alg HS256]
//   keyfile     path to the PEM private key (fapi2-client-key.pem)
//   issuerUrl   the realm issuer, e.g. http://localhost:8080/realms/kc-features-demo
//               -- this is both the client_assertion's iss/sub (client_id) and
//               its aud (the realm issuer URL the secure-client-authentication-assertion
//               executor requires as the sole audience)
//   --alg       override the signing algorithm to demonstrate a rejection
//               (the fapi-2-dpop-security-profile policy only allows PS256/
//               PS384/PS512/ES256/ES384/ES512; this flag exists to produce an
//               assertion signed with a disallowed algorithm like HS256)
import { readFileSync } from "node:fs";
import { createPrivateKey, createHmac, sign, randomBytes } from "node:crypto";

const [, , keyfile, issuerUrl] = process.argv;
const algIndex = process.argv.indexOf("--alg");
const alg = algIndex !== -1 ? process.argv[algIndex + 1] : "ES256";
const CLIENT_ID = "kc-fapi2-client";

if (!keyfile || !issuerUrl) {
  console.error("Usage: make-client-assertion.mjs <keyfile> <issuerUrl> [--alg <alg>]");
  process.exit(1);
}

function b64url(input) {
  return Buffer.from(input).toString("base64url");
}

const header = { typ: "JWT", alg, kid: "fapi2-demo-key" };
const now = Math.floor(Date.now() / 1000);
const payload = {
  iss: CLIENT_ID,
  sub: CLIENT_ID,
  aud: issuerUrl,
  jti: randomBytes(16).toString("base64url"),
  iat: now,
  exp: now + 60,
};

const signingInput = `${b64url(JSON.stringify(header))}.${b64url(JSON.stringify(payload))}`;

let signature;
if (alg === "ES256") {
  const privateKey = createPrivateKey(readFileSync(keyfile, "utf8"));
  // JOSE ES256 signatures are the raw 64-byte (r||s) IEEE P1363 encoding, not DER.
  signature = sign("sha256", Buffer.from(signingInput), { key: privateKey, dsaEncoding: "ieee-p1363" });
} else if (alg === "HS256") {
  // Deliberately wrong: HMAC with the (public!) client_id as the "secret", to
  // show the fapi-2-dpop-security-profile policy rejects any symmetric or
  // otherwise disallowed signing algorithm on the client assertion outright.
  signature = createHmac("sha256", CLIENT_ID).update(signingInput).digest();
} else {
  console.error(`Unsupported --alg ${alg} (this script only implements ES256 and HS256)`);
  process.exit(1);
}

console.log(`${signingInput}.${signature.toString("base64url")}`);
