#!/usr/bin/env node
// Builds a DPoP proof JWT (RFC 9449) using only Node's built-in crypto -- no
// npm dependencies. The EC P-256 keypair is generated once and cached on disk
// (next to this script) so every proof in a demo run is bound to the same key.
//
// Usage: node make-dpop-proof.mjs <keyfile> <htm> <htu> [accessToken]
//   keyfile      path to a JSON file this script creates/reuses to persist the keypair
//   htm          HTTP method of the request the proof is attached to (e.g. POST, GET)
//   htu          HTTP target URI of that request, without query/fragment
//   accessToken  if given, the proof's "ath" claim is set to the access token's hash
//                (required by the spec whenever a DPoP proof accompanies a resource request)
import { readFileSync, writeFileSync, existsSync } from "node:fs";
import { generateKeyPairSync, createPrivateKey, createHash, sign, randomBytes } from "node:crypto";

const [, , keyfile, htm, htu, accessToken] = process.argv;
if (!keyfile || !htm || !htu) {
  console.error("Usage: make-dpop-proof.mjs <keyfile> <htm> <htu> [accessToken]");
  process.exit(1);
}

function b64url(input) {
  return Buffer.from(input).toString("base64url");
}

function loadOrCreateKeypair() {
  if (existsSync(keyfile)) {
    const { privateKeyPem, publicJwk } = JSON.parse(readFileSync(keyfile, "utf8"));
    return { privateKey: createPrivateKey(privateKeyPem), publicJwk };
  }
  const { privateKey, publicKey } = generateKeyPairSync("ec", { namedCurve: "P-256" });
  const publicJwk = publicKey.export({ format: "jwk" });
  delete publicJwk.d; // EC public JWK never has 'd'; defensive only
  const privateKeyPem = privateKey.export({ format: "pem", type: "pkcs8" });
  writeFileSync(keyfile, JSON.stringify({ privateKeyPem, publicJwk }, null, 2));
  return { privateKey, publicJwk };
}

const { privateKey, publicJwk } = loadOrCreateKeypair();

const header = { typ: "dpop+jwt", alg: "ES256", jwk: publicJwk };
const payload = {
  jti: randomBytes(16).toString("base64url"),
  htm,
  htu,
  iat: Math.floor(Date.now() / 1000),
};
if (accessToken) {
  payload.ath = createHash("sha256").update(accessToken).digest("base64url");
}

const signingInput = `${b64url(JSON.stringify(header))}.${b64url(JSON.stringify(payload))}`;
// JOSE ES256 signatures are the raw 64-byte (r||s) IEEE P1363 encoding, not DER.
const signature = sign("sha256", Buffer.from(signingInput), { key: privateKey, dsaEncoding: "ieee-p1363" });

console.log(`${signingInput}.${signature.toString("base64url")}`);
