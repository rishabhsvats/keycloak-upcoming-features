#!/bin/bash
# Drives Standard Token Exchange V2 (RFC 8693) end-to-end against kc-features-demo:
#   1. Gets bob's token from kc-basics-client (Direct Grant) - decoded to show it's already
#      audienced for kc-token-exchange-client via an audience mapper on kc-basics-client.
#   2. Exchanges it: kc-token-exchange-client presents the subject token, client_secret, and
#      audience=kc-token-exchange-client -> gets back a fresh token re-audienced/re-azp'd to
#      itself, sub still bob.
#   3. Confirms the exchanged token is a real, valid token via introspection.
#   4. Rejection: requesting an audience the exchanging client can't obtain in its own tokens
#      (kc-dpop-client) - Standard Token Exchange's audience parameter only narrows, it never
#      grants an audience the requester doesn't already have.
# Usage: ./token-exchange-demo.sh
set -uo pipefail

BASE=http://localhost:8080/realms/kc-features-demo
TOKEN_URL="$BASE/protocol/openid-connect/token"
GRANT_TYPE="urn:ietf:params:oauth:grant-type:token-exchange"
SUBJECT_TYPE="urn:ietf:params:oauth:token-type:access_token"

decode_claims() { # decode_claims <jwt>
  python3 -I -c "
import sys, base64, json
s = sys.argv[1].split('.')[1]
s += '=' * (-len(s) % 4)
print(json.dumps(json.loads(base64.urlsafe_b64decode(s)), indent=2))
" "$1"
}

bob_token() { # bob_token <client_id>
  curl -s -X POST "$TOKEN_URL" \
    -d client_id="$1" -d grant_type=password -d username=bob -d password=bob-password \
    | python3 -I -c "import json,sys;print(json.load(sys.stdin).get('access_token',''))"
}

exchange() { # exchange <subject_token> <audience>
  curl -s -w "\nHTTP %{http_code}\n" -X POST "$TOKEN_URL" \
    -d grant_type="$GRANT_TYPE" -d client_id=kc-token-exchange-client \
    -d client_secret=kc-token-exchange-client-secret \
    -d subject_token="$1" -d subject_token_type="$SUBJECT_TYPE" \
    -d audience="$2"
}

echo "=== 1. Get bob's token from kc-basics-client ==="
SUBJECT_TOKEN=$(bob_token kc-basics-client)
echo "Subject token's claims (aud already lists kc-token-exchange-client, thanks to kc-basics-client's audience mapper):"
decode_claims "$SUBJECT_TOKEN"

echo
echo "=== 2. Exchange it for a token re-audienced/re-azp'd to kc-token-exchange-client ==="
RESP=$(exchange "$SUBJECT_TOKEN" kc-token-exchange-client)
echo "$RESP"
EXCHANGED_TOKEN=$(echo "$RESP" | head -n1 | python3 -I -c "import json,sys;print(json.load(sys.stdin).get('access_token',''))")
echo "Exchanged token's claims (sub unchanged, azp/aud now kc-token-exchange-client):"
decode_claims "$EXCHANGED_TOKEN"

echo
echo "=== 3. Confirm the exchanged token is genuinely valid (introspection) ==="
curl -s -X POST "$BASE/protocol/openid-connect/token/introspect" \
  -d client_id=kc-token-exchange-client -d client_secret=kc-token-exchange-client-secret \
  -d token="$EXCHANGED_TOKEN" \
  | python3 -I -c "import json,sys; d=json.load(sys.stdin); print(json.dumps({k: d[k] for k in ('active','sub','azp','aud','preferred_username')}, indent=2))"

echo
echo "=== 4. Rejected: requesting an audience kc-token-exchange-client can't obtain itself ==="
exchange "$SUBJECT_TOKEN" kc-dpop-client
