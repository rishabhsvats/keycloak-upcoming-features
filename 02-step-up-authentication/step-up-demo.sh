#!/bin/bash
# Drives a browser (authorization code) login against kc-features-demo over
# plain curl, requesting a given acr_values, and reports whether the step-up
# OTP form was shown. Usage: ./step-up-demo.sh silver   (or: gold)
set -uo pipefail

BASE=http://localhost:8080/realms/kc-features-demo
CLIENT_ID=kc-basics-client
REDIRECT_URI="http://localhost:8080/realms/kc-features-demo/account/"
ACR_VALUES="${1:?usage: step-up-demo.sh <silver|gold>}"
OTP_SECRET="BX3YRJ22AMR6RR2S"
JAR=$(mktemp)
AFTER_PW=$(mktemp)
trap 'rm -f "$JAR" "$AFTER_PW"' EXIT

# PKCE is required by this realm's client (pkce.code.challenge.method=S256).
CODE_VERIFIER="abcdefghij0123456789ABCDEFGHIJ0123456789abc"
CODE_CHALLENGE=$(printf '%s' "$CODE_VERIFIER" | openssl dgst -binary -sha256 | openssl base64 -A | tr '+/' '-_' | tr -d '=')
REDIRECT_URI_ENC=$(python3 -c "import urllib.parse,sys;print(urllib.parse.quote(sys.argv[1]))" "$REDIRECT_URI")

echo "=== 1. GET the authorization endpoint, requesting acr_values=$ACR_VALUES ==="
AUTH_URL="$BASE/protocol/openid-connect/auth?client_id=$CLIENT_ID&redirect_uri=$REDIRECT_URI_ENC&response_type=code&scope=openid&acr_values=$ACR_VALUES&code_challenge=$CODE_CHALLENGE&code_challenge_method=S256"
LOGIN_PAGE=$(curl -s -c "$JAR" -b "$JAR" "$AUTH_URL")
FORM_ACTION=$(echo "$LOGIN_PAGE" | grep -o 'action="[^"]*"' | head -1 | sed 's/action="//;s/"$//' | sed 's/&amp;/\&/g')

echo "=== 2. POST username + password ==="
curl -s -c "$JAR" -b "$JAR" -D - -o "$AFTER_PW" \
  --data-urlencode "username=alice" --data-urlencode "password=alice-password" --data-urlencode "login=Sign In" \
  "$FORM_ACTION" > /tmp/step-up-demo-headers.txt
PW_HEADERS=$(cat /tmp/step-up-demo-headers.txt)

if grep -qi "One-time code\|kc-otp-login-form" "$AFTER_PW"; then
  echo ">>> Step-up triggered: OTP form shown after password"
  OTP_FORM_ACTION=$(grep -o 'action="[^"]*"' "$AFTER_PW" | head -1 | sed 's/action="//;s/"$//' | sed 's/&amp;/\&/g')
  OTP_CODE=$(OTP_SECRET="$OTP_SECRET" python3 -c "
import hmac, hashlib, struct, time, os
secret = os.environ['OTP_SECRET'].encode()
counter = int(time.time() // 30)
h = hmac.new(secret, struct.pack('>Q', counter), hashlib.sha1).digest()
o = h[-1] & 0x0F
code = struct.unpack('>I', h[o:o+4])[0] & 0x7fffffff
print(f'{code % 1000000:06d}')
")
  echo "    Submitting TOTP code: $OTP_CODE"
  RESP_HEADERS=$(curl -s -c "$JAR" -b "$JAR" -D - -o /dev/null \
    --data-urlencode "otp=$OTP_CODE" "$OTP_FORM_ACTION")
else
  echo ">>> No step-up: login completed with password alone"
  RESP_HEADERS="$PW_HEADERS"
fi

CODE=$(echo "$RESP_HEADERS" | grep -oi "code=[^&[:space:]]*" | tail -1 | sed 's/code=//' | tr -d '\r')
echo "=== 3. Exchange the authorization code for tokens ==="
TOKEN_JSON=$(curl -s -X POST "$BASE/protocol/openid-connect/token" \
  -d "grant_type=authorization_code" -d "client_id=$CLIENT_ID" -d "code=$CODE" \
  -d "redirect_uri=$REDIRECT_URI" -d "code_verifier=$CODE_VERIFIER")

echo "$TOKEN_JSON" | python3 -c "
import json, sys, base64
d = json.load(sys.stdin)
if 'error' in d:
    print('TOKEN ERROR:', d); sys.exit(1)
payload = d['id_token'].split('.')[1]
payload += '=' * (-len(payload) % 4)
claims = json.loads(base64.urlsafe_b64decode(payload))
print(f\"id_token acr claim: {claims.get('acr')}\")
"
