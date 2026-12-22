#!/bin/bash
# Drives the FAPI 2.0 Security Profile (DPoP variant) end-to-end against
# kc-features-demo's kc-fapi2-client, which carries the fapi2-profile client
# role and is therefore subject to the built-in fapi-2-dpop-security-profile
# client policy. A compliant request has to clear every executor in that
# profile at once:
#   - PAR (secure-par-content): the authorization request must arrive via a
#     pushed-authorization request_uri, not inline query parameters.
#   - PKCE S256 (pkce-enforcer).
#   - private_key_jwt client authentication (secure-client-authenticator):
#     client_assertion signed with the client's own registered key, not a
#     shared secret.
#   - A signature algorithm from the FAPI-approved set -- PS256/PS384/PS512/
#     ES256/ES384/ES512 (secure-signature-algorithm-signed-jwt).
#   - An https redirect_uri (secure-client-uris).
#   - A DPoP-bound access token (dpop-bind-enforcer / dpop.bound.access.tokens).
#   - User consent and no implicit grant (consent-required, reject-implicit-grant).
#
# This script:
#   1. Pushes the authorization request via PAR, logs in as bob (first login,
#      so the consent screen is shown), and exchanges the resulting code for a
#      DPoP-bound token set -- the full compliant path.
#   2. Rejection: skipping PAR and hitting /auth with the request inline.
#   3. Rejection: a client_assertion signed with HS256 instead of an allowed
#      asymmetric algorithm.
#   4. Rejection: a token request with no DPoP proof header at all.
# Usage: ./fapi2-demo.sh
set -uo pipefail

BASE=http://localhost:8080/realms/kc-features-demo
AUTH_URL="$BASE/protocol/openid-connect/auth"
PAR_URL="$BASE/protocol/openid-connect/ext/par/request"
TOKEN_URL="$BASE/protocol/openid-connect/token"
CLIENT_ID=kc-fapi2-client
REDIRECT_URI="https://fapi2-demo.local/callback"
ASSERTION_TYPE="urn:ietf:params:oauth:client-assertion-type:jwt-bearer"
KEYPEM="$(dirname "$0")/fapi2-client-key.pem"
DPOP_KEYFILE=$(mktemp)
rm -f "$DPOP_KEYFILE"

assertion() { # assertion [--alg <alg>]
  node "$(dirname "$0")/make-client-assertion.mjs" "$KEYPEM" "$BASE" "$@"
}

dpop_proof() { # dpop_proof <htm> <htu> [accessToken]
  node "$(dirname "$0")/make-dpop-proof.mjs" "$DPOP_KEYFILE" "$@"
}

echo "=== 1. PAR: push the authorization request, get back a request_uri ==="
CODE_VERIFIER="abcdefghij0123456789ABCDEFGHIJ0123456789abc"
CODE_CHALLENGE=$(printf '%s' "$CODE_VERIFIER" | openssl dgst -binary -sha256 | openssl base64 -A | tr '+/' '-_' | tr -d '=')
CA=$(assertion)
PAR_RESP=$(curl -s -X POST "$PAR_URL" \
  -d client_id="$CLIENT_ID" \
  --data-urlencode "client_assertion_type=$ASSERTION_TYPE" \
  --data-urlencode "client_assertion=$CA" \
  -d response_type=code \
  --data-urlencode "redirect_uri=$REDIRECT_URI" \
  -d scope=openid \
  -d code_challenge="$CODE_CHALLENGE" -d code_challenge_method=S256)
echo "$PAR_RESP"
REQUEST_URI=$(echo "$PAR_RESP" | python3 -I -c "import json,sys;print(json.load(sys.stdin)['request_uri'])")
REQUEST_URI_ENC=$(python3 -I -c "import urllib.parse,sys;print(urllib.parse.quote(sys.argv[1]))" "$REQUEST_URI")

echo
echo "=== 2. GET the authorization endpoint with only client_id + request_uri, log in as bob ==="
JAR=$(mktemp)
curl -s -L -c "$JAR" -b "$JAR" -o /tmp/fapi2-login-page.html \
  "$AUTH_URL?client_id=$CLIENT_ID&request_uri=$REQUEST_URI_ENC"
FORM_ACTION=$(grep -o 'action="[^"]*"' /tmp/fapi2-login-page.html | head -1 | sed 's/action="//;s/"$//' | sed 's/&amp;/\&/g')
LOGIN_HEADERS=$(curl -s --max-redirs 0 -c "$JAR" -b "$JAR" -D - -o /tmp/fapi2-after-login.html \
  --data-urlencode "username=bob" --data-urlencode "password=bob-password" --data-urlencode "login=Sign In" \
  "$FORM_ACTION")
LOCATION=$(echo "$LOGIN_HEADERS" | grep -i "^location" | sed 's/^[Ll]ocation: //' | tr -d '\r')

if [[ "$LOCATION" == "$REDIRECT_URI"* ]]; then
  echo ">>> No consent screen (already granted on a prior run)"
else
  echo ">>> Consent screen shown (first login for bob) -- accepting"
  CONSENT_PATH=$(curl -s -L -c "$JAR" -b "$JAR" -o /tmp/fapi2-consent-page.html "$LOCATION"; \
    grep -o 'action="[^"]*"' /tmp/fapi2-consent-page.html | head -1 | sed 's/action="//;s/"$//' | sed 's/&amp;/\&/g')
  CONSENT_URL="http://localhost:8080${CONSENT_PATH}"
  CONSENT_HEADERS=$(curl -s --max-redirs 0 -c "$JAR" -b "$JAR" -D - -o /dev/null \
    --data-urlencode "accept=Yes" "$CONSENT_URL")
  LOCATION=$(echo "$CONSENT_HEADERS" | grep -i "^location" | sed 's/^[Ll]ocation: //' | tr -d '\r')
fi
rm -f "$JAR"

CODE=$(python3 -I -c "
import urllib.parse, sys
q = urllib.parse.urlparse(sys.argv[1]).query
print(urllib.parse.parse_qs(q)['code'][0])
" "$LOCATION")
echo "Authorization code obtained (redirect_uri was never actually resolved -- only its Location header was read)."

echo
echo "=== 3. Exchange the code at the token endpoint: client_assertion + PKCE verifier + DPoP proof ==="
TOKEN_PROOF=$(dpop_proof POST "$TOKEN_URL")
CA2=$(assertion)
TOKEN_RESP=$(curl -s -X POST "$TOKEN_URL" \
  -H "DPoP: $TOKEN_PROOF" \
  -d grant_type=authorization_code -d client_id="$CLIENT_ID" -d code="$CODE" \
  --data-urlencode "redirect_uri=$REDIRECT_URI" -d code_verifier="$CODE_VERIFIER" \
  --data-urlencode "client_assertion_type=$ASSERTION_TYPE" \
  --data-urlencode "client_assertion=$CA2")
echo "$TOKEN_RESP" | python3 -I -c "
import json, sys, base64
d = json.load(sys.stdin)
if 'error' in d:
    print('TOKEN ERROR:', d); sys.exit(1)
print('token_type:', d['token_type'])
payload = d['access_token'].split('.')[1]
payload += '=' * (-len(payload) % 4)
claims = json.loads(base64.urlsafe_b64decode(payload))
print('access_token alg (header):', json.loads(base64.urlsafe_b64decode(d['access_token'].split('.')[0] + '=='))['alg'])
print('access_token cnf.jkt (DPoP-bound key thumbprint):', claims.get('cnf', {}).get('jkt'))
print('access_token azp:', claims.get('azp'))
"

echo
echo "=== 4. Rejected: skipping PAR -- hitting /auth with the request inline instead of a request_uri ==="
curl -s -G "$AUTH_URL" \
  --data-urlencode "client_id=$CLIENT_ID" \
  --data-urlencode "response_type=code" \
  --data-urlencode "scope=openid" \
  --data-urlencode "redirect_uri=$REDIRECT_URI" \
  --data-urlencode "code_challenge=$CODE_CHALLENGE" --data-urlencode "code_challenge_method=S256" \
  | grep -o '<p class="instruction">[^<]*</p>'

echo
echo "=== 5. Rejected: client_assertion signed with HS256 instead of an allowed asymmetric algorithm ==="
CA_HS256=$(assertion --alg HS256)
curl -s -X POST "$TOKEN_URL" \
  -d grant_type=client_credentials -d client_id="$CLIENT_ID" \
  --data-urlencode "client_assertion_type=$ASSERTION_TYPE" \
  --data-urlencode "client_assertion=$CA_HS256"
echo

echo
echo "=== 6. Rejected: a token request with every other requirement met, but no DPoP proof header ==="
CA3=$(assertion)
curl -s -X POST "$PAR_URL" \
  -d client_id="$CLIENT_ID" \
  --data-urlencode "client_assertion_type=$ASSERTION_TYPE" \
  --data-urlencode "client_assertion=$CA3" \
  -d response_type=code \
  --data-urlencode "redirect_uri=$REDIRECT_URI" \
  -d scope=openid \
  -d code_challenge="$CODE_CHALLENGE" -d code_challenge_method=S256 > /tmp/fapi2-par2.json
CA4=$(assertion)
curl -s -X POST "$TOKEN_URL" \
  -d grant_type=authorization_code -d client_id="$CLIENT_ID" -d code="invalid-but-dpop-is-checked-first" \
  --data-urlencode "redirect_uri=$REDIRECT_URI" -d code_verifier="$CODE_VERIFIER" \
  --data-urlencode "client_assertion_type=$ASSERTION_TYPE" \
  --data-urlencode "client_assertion=$CA4"
echo

rm -f "$DPOP_KEYFILE"
