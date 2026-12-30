#!/usr/bin/env node
// Verifies a Security Event Token (SET) -- a JWS-signed RFC 8417 token --
// against the SSF transmitter's JWKS, using only Node's built-in crypto (no
// npm dependencies), the same no-deps style as 04-dpop/make-dpop-proof.mjs.
//
// Usage: node verify-set.mjs <jwksUrl> <setJwt>
import { createPublicKey, createVerify } from "node:crypto";

const [, , jwksUrl, setJwt] = process.argv;
if (!jwksUrl || !setJwt) {
  console.error("Usage: verify-set.mjs <jwksUrl> <setJwt>");
  process.exit(1);
}

function b64urlToBuf(s) {
  return Buffer.from(s, "base64url");
}

const [headerB64, payloadB64, sigB64] = setJwt.split(".");
const header = JSON.parse(b64urlToBuf(headerB64).toString("utf8"));
const payload = JSON.parse(b64urlToBuf(payloadB64).toString("utf8"));

if (header.typ !== "secevent+jwt") {
  console.error(`WARNING: unexpected typ header "${header.typ}" (expected "secevent+jwt" per RFC 8417)`);
}

const res = await fetch(jwksUrl);
const jwks = await res.json();
const jwk = jwks.keys.find((k) => k.kid === header.kid);
if (!jwk) {
  console.error(`No JWKS key found for kid ${header.kid}`);
  process.exit(1);
}

const publicKey = createPublicKey({ key: jwk, format: "jwk" });
const signingInput = `${headerB64}.${payloadB64}`;
const verifier = createVerify("RSA-SHA256");
verifier.update(signingInput);
verifier.end();
const valid = verifier.verify(publicKey, b64urlToBuf(sigB64));

console.log("header:", JSON.stringify(header, null, 2));
console.log("payload:", JSON.stringify(payload, null, 2));
console.log(`signature valid (RS256, kid=${header.kid}):`, valid);
process.exit(valid ? 0 : 1);
