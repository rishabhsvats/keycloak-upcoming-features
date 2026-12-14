import crypto from 'node:crypto';

// Keycloak stores an OTP credential's secretData.value as the *raw* HMAC key
// bytes (its own UTF-8 bytes) - not base32-decoded. Base32 is only used when
// presenting the secret to an authenticator app via QR/otpauth URI.
export function totp(secretRaw, step = 30, digits = 6) {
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

// Keycloak rejects a previously-used TOTP code, so wait for a fresh window
// with enough time left to submit before generating the code.
export async function freshTotp(secretRaw, step = 30, digits = 6, minSecondsLeft = 20) {
  const secondsIntoWindow = Math.floor(Date.now() / 1000) % step;
  const secondsLeft = step - secondsIntoWindow;
  if (secondsLeft < minSecondsLeft) {
    await new Promise((r) => setTimeout(r, (secondsLeft + 1) * 1000));
  }
  return totp(secretRaw, step, digits);
}
