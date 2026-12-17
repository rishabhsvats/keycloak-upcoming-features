// DPoP proof JWT helpers shared by the legit client and the "attacker"
// simulation in server.mjs. Uses only Node's built-in crypto, same approach as
// ../make-dpop-proof.mjs, but operating on in-memory key material (a real
// client never writes its private key to disk per request).
import { generateKeyPairSync, createPrivateKey, createHash, sign, randomBytes } from 'node:crypto';

export function generateKeypair() {
  const { privateKey, publicKey } = generateKeyPairSync('ec', { namedCurve: 'P-256' });
  const publicJwk = publicKey.export({ format: 'jwk' });
  const privateKeyPem = privateKey.export({ format: 'pem', type: 'pkcs8' });
  return { privateKeyPem, publicJwk };
}

function b64url(input) {
  return Buffer.from(input).toString('base64url');
}

export function buildProof({ privateKeyPem, publicJwk }, htm, htu, accessToken) {
  const header = { typ: 'dpop+jwt', alg: 'ES256', jwk: publicJwk };
  const payload = {
    jti: randomBytes(16).toString('base64url'),
    htm,
    htu,
    iat: Math.floor(Date.now() / 1000),
  };
  if (accessToken) {
    payload.ath = createHash('sha256').update(accessToken).digest('base64url');
  }
  const signingInput = `${b64url(JSON.stringify(header))}.${b64url(JSON.stringify(payload))}`;
  const signature = sign('sha256', Buffer.from(signingInput), {
    key: createPrivateKey(privateKeyPem),
    dsaEncoding: 'ieee-p1363',
  });
  return `${signingInput}.${signature.toString('base64url')}`;
}
