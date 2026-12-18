#!/bin/bash
# Drives Federated client authentication (clientAuthenticatorType federated-jwt) end-to-end:
# kc-federated-client in kc-features-demo authenticates to the token endpoint using a
# client_assertion minted by an entirely separate realm (external-issuer-demo), standing in
# for a real external OIDC/SPIFFE/Kubernetes identity provider - no client secret involved.
#   1. Gets an access token from the external realm for workload-a (client credentials grant).
#   2. Presents that token as client_assertion to kc-features-demo's token endpoint -> accepted,
#      kc-federated-client gets back its own access token.
#   3. Rejection: a token from workload-b (same external issuer, different/untrusted subject).
#   4. Rejection: the same, legitimate workload-a token with its signature tampered.
#   5. Rejection: replaying the exact same workload-a token a second time (reuse detection).
# Usage: ./federated-client-auth-demo.sh
set -uo pipefail

BASE=http://localhost:8080/realms/kc-features-demo
EXT_BASE=http://localhost:8080/realms/external-issuer-demo
TOKEN_URL="$BASE/protocol/openid-connect/token"
EXT_TOKEN_URL="$EXT_BASE/protocol/openid-connect/token"
ASSERTION_TYPE="urn:ietf:params:oauth:client-assertion-type:jwt-bearer"

external_token() { # external_token <client_id> <client_secret>
  curl -s -X POST "$EXT_TOKEN_URL" \
    -d grant_type=client_credentials -d client_id="$1" -d client_secret="$2" \
    | python3 -I -c "import json,sys;print(json.load(sys.stdin).get('access_token',''))"
}

decode_claims() { # decode_claims <jwt>
  python3 -I -c "
import sys, base64, json
s = sys.argv[1].split('.')[1]
s += '=' * (-len(s) % 4)
print(json.dumps(json.loads(base64.urlsafe_b64decode(s)), indent=2))
" "$1"
}

federated_grant() { # federated_grant <client_assertion>
  curl -s -w "\nHTTP %{http_code}\n" -X POST "$TOKEN_URL" \
    -d grant_type=client_credentials -d client_id=kc-federated-client \
    --data-urlencode "client_assertion_type=$ASSERTION_TYPE" \
    --data-urlencode "client_assertion=$1"
}

echo "=== 1. Get an access token from the EXTERNAL issuer (workload-a) - this is the federated credential ==="
EXT_TOKEN=$(external_token workload-a workload-a-secret)
echo "External token's claims (iss/aud/sub are what Keycloak will check):"
decode_claims "$EXT_TOKEN"

echo
echo "=== 2. Present it as client_assertion to kc-features-demo's token endpoint - no client secret sent at all ==="
federated_grant "$EXT_TOKEN"

echo
echo "=== 3. Rejected: a token from workload-b - same trusted issuer, but an untrusted subject ==="
EXT_TOKEN_B=$(external_token workload-b workload-b-secret)
federated_grant "$EXT_TOKEN_B"

echo
echo "=== 4. Rejected: the legitimate workload-a token, with its signature tampered ==="
EXT_TOKEN_A=$(external_token workload-a workload-a-secret)
TAMPERED=$(python3 -I -c "
import sys
header, payload, sig = sys.argv[1].split('.')
# Flip one character well inside the signature (not its last base64 group,
# where a changed character can land on unused padding bits and decode
# to the same bytes).
i = len(sig) // 2
flipped = 'A' if sig[i] != 'A' else 'B'
sig = sig[:i] + flipped + sig[i+1:]
print('.'.join([header, payload, sig]))
" "$EXT_TOKEN_A")
federated_grant "$TAMPERED"

echo
echo "=== 5. Rejected: replaying the exact same workload-a token a second time (reuse detection) ==="
EXT_TOKEN_A2=$(external_token workload-a workload-a-secret)
echo "First use:"
federated_grant "$EXT_TOKEN_A2" | tail -1
echo "Replay:"
federated_grant "$EXT_TOKEN_A2"
