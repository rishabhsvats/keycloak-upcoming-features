#!/usr/bin/env node
// Prints a TOTP code for a Keycloak OTP credential seeded via realm import.
//
// Keycloak stores an OTP credential's secretData.value as the *raw* HMAC key
// bytes (its own UTF-8 bytes) - not base32-decoded. Base32 only comes into
// play when presenting a secret to an authenticator app (QR / otpauth URI).
// This generator computes against the raw secret string for exactly that
// reason - a generator that base32-decodes first (correct for real
// authenticator apps) computes the wrong code against a secret seeded
// directly via realm import, like alice's below.
//
// Usage:
//   node generate-otp.mjs                  # alice's seeded OTP secret
//   node generate-otp.mjs <secret>          # any other raw secret
//   node generate-otp.mjs <secret> --watch  # reprint every second until the code rotates

import crypto from 'node:crypto';

const ALICE_SECRET = 'BX3YRJ22AMR6RR2S';

function totp(secretRaw, step = 30, digits = 6) {
  const key = Buffer.from(secretRaw, 'utf8');
  const counter = Math.floor(Date.now() / 1000 / step);
  const msg = Buffer.alloc(8);
  msg.writeBigUInt64BE(BigInt(counter));
  const h = crypto.createHmac('sha1', key).update(msg).digest();
  const offset = h[h.length - 1] & 0xf;
  const code =
    ((h[offset] & 0x7f) << 24) | ((h[offset + 1] & 0xff) << 16) | ((h[offset + 2] & 0xff) << 8) | (h[offset + 3] & 0xff);
  return (code % 10 ** digits).toString().padStart(digits, '0');
}

function secondsLeftInWindow(step = 30) {
  return step - (Math.floor(Date.now() / 1000) % step);
}

const args = process.argv.slice(2);
const watch = args.includes('--watch');
const secret = args.find((a) => a !== '--watch') ?? ALICE_SECRET;

if (secret === ALICE_SECRET && !args.includes(ALICE_SECRET)) {
  console.error(`(using alice's seeded OTP secret - pass a secret as the first argument to use another)`);
}

function printOnce() {
  console.log(`${totp(secret)}  (${secondsLeftInWindow()}s left in this window)`);
}

if (!watch) {
  printOnce();
} else {
  printOnce();
  setInterval(printOnce, 1000);
}
