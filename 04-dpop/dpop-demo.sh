#!/bin/bash
# Drives DPoP (Demonstrating Proof-of-Possession) end-to-end against
# kc-features-demo's kc-dpop-client (dpop.bound.access.tokens required):
#   1. Generates a client-held EC P-256 keypair and builds a DPoP proof JWT for
#      the token endpoint, then exchanges bob's password for a DPoP-bound
#      access token (token_type: DPoP, cnf.jkt in the token).
#   2. Calls UserInfo with the matching proof -> accepted.
#   3. Calls UserInfo as a plain Bearer token (no proof) -> rejected.
#   4. Calls UserInfo with the DPoP auth scheme but no proof header -> rejected.
#   5. Calls UserInfo with a proof signed by a *different* key -> rejected.
# Usage: ./dpop-demo.sh
set -uo pipefail

BASE=http://localhost:8080/realms/kc-features-demo
TOKEN_URL="$BASE/protocol/openid-connect/token"
USERINFO_URL="$BASE/protocol/openid-connect/userinfo"
CLIENT_ID=kc-dpop-client
KEYFILE=$(mktemp)
rm -f "$KEYFILE"

proof() { # proof <htm> <htu> [accessToken]
  node "$(dirname "$0")/make-dpop-proof.mjs" "$KEYFILE" "$@"
}

echo "=== 1. Token request bound to a fresh client-held key ==="
TOKEN_PROOF=$(proof POST "$TOKEN_URL")
TOKEN_RESP=$(curl -s -X POST "$TOKEN_URL" \
  -H "DPoP: $TOKEN_PROOF" \
  -d grant_type=password -d client_id="$CLIENT_ID" -d username=bob -d password=bob-password -d scope=openid)
ACCESS_TOKEN=$(python3 -I -c "import json,sys;print(json.load(sys.stdin).get('access_token',''))" <<<"$TOKEN_RESP")
TOKEN_TYPE=$(python3 -I -c "import json,sys;print(json.load(sys.stdin).get('token_type',''))" <<<"$TOKEN_RESP")
JKT=$(python3 -I -c "
import json, base64, sys
token = json.load(sys.stdin).get('access_token', '')
payload = json.loads(base64.urlsafe_b64decode(token.split('.')[1] + '=='))
print(payload.get('cnf', {}).get('jkt', ''))
" <<<"$TOKEN_RESP")
echo "token_type: $TOKEN_TYPE"
echo "access token's cnf.jkt (thumbprint of the bound key): $JKT"

echo
echo "=== 2. UserInfo with the Authorization: DPoP scheme + a fresh matching proof ==="
MATCHING_PROOF=$(proof GET "$USERINFO_URL" "$ACCESS_TOKEN")
curl -s -w "\nHTTP %{http_code}\n" "$USERINFO_URL" \
  -H "Authorization: DPoP $ACCESS_TOKEN" -H "DPoP: $MATCHING_PROOF"

echo
echo "=== 3. Same token replayed as plain Bearer (no DPoP proof at all) -> rejected ==="
curl -s -w "\nHTTP %{http_code}\n" "$USERINFO_URL" -H "Authorization: Bearer $ACCESS_TOKEN"

echo
echo "=== 4. Authorization: DPoP scheme but the DPoP proof header is missing -> rejected ==="
curl -s -w "\nHTTP %{http_code}\n" "$USERINFO_URL" -H "Authorization: DPoP $ACCESS_TOKEN"

echo
echo "=== 5. Proof signed by a DIFFERENT key than the one the token is bound to -> rejected ==="
OTHER_KEYFILE=$(mktemp)
rm -f "$OTHER_KEYFILE"
MISMATCHED_PROOF=$(node "$(dirname "$0")/make-dpop-proof.mjs" "$OTHER_KEYFILE" GET "$USERINFO_URL" "$ACCESS_TOKEN")
curl -s -w "\nHTTP %{http_code}\n" "$USERINFO_URL" \
  -H "Authorization: DPoP $ACCESS_TOKEN" -H "DPoP: $MISMATCHED_PROOF"

rm -f "$KEYFILE" "$OTHER_KEYFILE"
