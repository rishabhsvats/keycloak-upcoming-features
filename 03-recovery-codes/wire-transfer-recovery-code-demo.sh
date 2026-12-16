#!/bin/bash
# Drives the real demo app (not Keycloak directly) through its normal, unmodified
# OIDC redirects to prove Chapter 03's Recovery Authentication Codes work as a
# real-world fallback when a user can't complete the OTP step-up required to reach
# the gold-ACR /wire-transfer page:
#   1. Logs into the app as alice (plain login, no acr requested -> session ACR
#      ends up "silver").
#   2. Hits /wire-transfer; the app redirects to /login?acr=gold, which bounces to
#      Keycloak's hosted login. Keycloak defaults to the OTP form; the script picks
#      "Try Another Way" -> "Recovery Authentication Code" instead and submits code #1.
#   3. Follows Keycloak's redirect back through the app's own /callback, and loads
#      the real /wire-transfer page, confirming it renders (ACR gold) instead of
#      redirecting again.
# Requires: podman-compose up -d (base stack) and the app running
# (cd 02-step-up-authentication/app && npm start) on http://localhost:4001.
set -uo pipefail

KC_BASE=http://localhost:8080/realms/kc-features-demo
ADMIN_BASE=http://localhost:8080/admin/realms/kc-features-demo
APP_BASE=http://localhost:4001

html_attr() { # html_attr <file> <regex-with-one-group>
  python3 -c "
import re, sys
html = open(sys.argv[1]).read()
m = re.search(sys.argv[2], html, re.S)
print(m.group(1).replace('&amp;', '&') if m else '')
" "$1" "$2"
}

form_action_by_id() { # form_action_by_id <file> <form-id>   (attribute order on <form> varies)
  python3 -c "
import re, sys
html = open(sys.argv[1]).read()
form_id = sys.argv[2]
for tag in re.findall(r'<form\b[^>]*>', html):
    if f'id=\"{form_id}\"' in tag:
        m = re.search(r'action=\"([^\"]*)\"', tag)
        if m:
            print(m.group(1).replace('&amp;', '&'))
            break
" "$1" "$2"
}

location_of() { # location_of <headers-file>
  grep -i '^Location:' "$1" | sed 's/Location: //I' | tr -d '\r'
}

echo "=== 0. Admin: make sure alice has a Recovery Authentication Codes credential ==="
ADMIN_TOKEN=$(curl -s -X POST "http://localhost:8080/realms/master/protocol/openid-connect/token" \
  -d grant_type=password -d client_id=admin-cli -d username=admin -d password=admin \
  | python3 -c "import json,sys;print(json.load(sys.stdin)['access_token'])")
ALICE_ID=$(curl -s "$ADMIN_BASE/users?username=alice" -H "Authorization: Bearer $ADMIN_TOKEN" \
  | python3 -c "import json,sys;print(json.load(sys.stdin)[0]['id'])")
curl -s -o /dev/null -X PUT "$ADMIN_BASE/users/$ALICE_ID" \
  -H "Authorization: Bearer $ADMIN_TOKEN" -H "Content-Type: application/json" \
  -d '{"requiredActions":["CONFIGURE_RECOVERY_AUTHN_CODES"]}'

JAR=$(mktemp)
trap 'rm -f "$JAR" "$P1" "$P2" "$P3" "$P4" "$P5" "$P6"' EXIT
P1=$(mktemp); P2=$(mktemp); P3=$(mktemp); P4=$(mktemp); P5=$(mktemp); P6=$(mktemp)

# This piggybacks the same "visit the app, get redirected into a plain login,
# let Keycloak force the pending required action, scrape+confirm the generated
# codes" sequence as 03-recovery-codes/recovery-codes-demo.sh, just entered via
# the app's own /login redirect instead of hitting Keycloak directly.
curl -s -c "$JAR" -b "$JAR" -o /dev/null "$APP_BASE/profile"
LOGIN_URL=$(python3 -c "
import urllib.parse
print('$APP_BASE/login?returnTo=' + urllib.parse.quote('/profile'))
")
AUTH_REDIRECT=$(mktemp)
curl -s -c "$JAR" -b "$JAR" -D "$AUTH_REDIRECT" -o /dev/null "$LOGIN_URL"
KC_LOGIN_PAGE_URL=$(location_of "$AUTH_REDIRECT")
LOGIN_PAGE=$(curl -s -c "$JAR" -b "$JAR" "$KC_LOGIN_PAGE_URL")
PW_ACTION=$(echo "$LOGIN_PAGE" | grep -o 'action="[^"]*"' | head -1 | sed 's/action="//;s/"$//' | sed 's/&amp;/\&/g')
curl -s -c "$JAR" -b "$JAR" -D "$P1" -o /dev/null \
  --data-urlencode "username=alice" --data-urlencode "password=alice-password" --data-urlencode "login=Sign In" \
  "$PW_ACTION"
REQUIRED_ACTION_URL=$(location_of "$P1")

if [[ "$REQUIRED_ACTION_URL" == *CONFIGURE_RECOVERY_AUTHN_CODES* ]]; then
  curl -s -c "$JAR" -b "$JAR" -o "$P2" "$REQUIRED_ACTION_URL"
  SETUP_ACTION=$(form_action_by_id "$P2" "kc-recovery-codes-settings-form")
  CODES=$(html_attr "$P2" 'name="generatedRecoveryAuthnCodes"[^>]*value="([^"]*)"')
  GENERATED_AT=$(html_attr "$P2" 'name="generatedAt"[^>]*value="([^"]*)"')
  USER_LABEL=$(html_attr "$P2" 'name="userLabel"[^>]*value="([^"]*)"')
  echo "Generated recovery codes for alice (showing code #1 only): $(echo "$CODES" | cut -d, -f1)"
  curl -s -c "$JAR" -b "$JAR" -D "$P3" -o /dev/null \
    --data-urlencode "generatedRecoveryAuthnCodes=$CODES" \
    --data-urlencode "generatedAt=$GENERATED_AT" \
    --data-urlencode "userLabel=$USER_LABEL" \
    --data-urlencode "kcRecoveryCodesConfirmationCheck=on" \
    --data-urlencode "login=Complete setup" \
    "$SETUP_ACTION"
  APP_CALLBACK_URL=$(location_of "$P3")
  CODE_1=$(echo "$CODES" | cut -d, -f1)
else
  # Already has codes from a previous run of this script; can't re-read them, so
  # fail loudly rather than guessing - rerun from a fresh `podman-compose up`.
  echo "alice already has recovery codes configured and this run can't read them back;"
  echo "restart the base stack (podman-compose down && up -d) to run this demo fresh."
  exit 1
fi

curl -s -c "$JAR" -b "$JAR" -o /dev/null "$APP_CALLBACK_URL"
echo ">>> Logged into the app as alice (plain login, no acr requested)"
echo

echo "=== 1. Visit the real /wire-transfer page - app forces a gold step-up ==="
WIRE_REDIRECT=$(mktemp)
curl -s -c "$JAR" -b "$JAR" -D "$WIRE_REDIRECT" -o /dev/null "$APP_BASE/wire-transfer"
STEPUP_LOGIN_URL="$APP_BASE$(location_of "$WIRE_REDIRECT")"
echo "App redirected to: $STEPUP_LOGIN_URL"
AUTH_REDIRECT2=$(mktemp)
curl -s -c "$JAR" -b "$JAR" -D "$AUTH_REDIRECT2" -o /dev/null "$STEPUP_LOGIN_URL"
KC_GOLD_URL=$(location_of "$AUTH_REDIRECT2")
curl -s -c "$JAR" -b "$JAR" -o "$P4" "$KC_GOLD_URL"
echo "Keycloak shows: $(grep -o '<!-- template: [^>]*-->' "$P4" | head -1)"

echo
echo "=== 2. Pretend alice lost her authenticator app: pick Recovery Authentication Code ==="
TRY_ACTION=$(form_action_by_id "$P4" "kc-select-try-another-way-form")
curl -s -c "$JAR" -b "$JAR" -o "$P5" --data-urlencode "tryAnotherWay=on" "$TRY_ACTION"
SELECT_ACTION=$(form_action_by_id "$P5" "kc-select-credential-form")
EXEC_ID=$(python3 -c "
import re
html = open('$P5').read()
for li in re.findall(r'<li[^>]*>.*?</li>', html, re.S):
    if 'Recovery Authentication Code' in li:
        m = re.search(r'name=\"authenticationExecution\" value=\"([^\"]*)\"', li)
        if m:
            print(m.group(1)); break
")
curl -s -c "$JAR" -b "$JAR" -o "$P6" --data-urlencode "authenticationExecution=$EXEC_ID" "$SELECT_ACTION"
echo "Server prompts for: $(python3 -c "
import re
html = open('$P6').read()
text = re.sub(r'<[^>]+>', ' ', html); text = re.sub(r'\s+', ' ', text)
i = text.find('Recovery code #')
print(text[i:i+16])
")"

RECOV_ACTION=$(form_action_by_id "$P6" "kc-recovery-code-login-form")
FINAL_HEADERS=$(mktemp)
curl -s -c "$JAR" -b "$JAR" -D "$FINAL_HEADERS" -o /dev/null \
  --data-urlencode "recoveryCodeInput=$CODE_1" --data-urlencode "login=Sign In" "$RECOV_ACTION"
APP_CALLBACK_2=$(location_of "$FINAL_HEADERS")
CALLBACK_REDIRECT=$(mktemp)
curl -s -c "$JAR" -b "$JAR" -D "$CALLBACK_REDIRECT" -o /dev/null "$APP_CALLBACK_2"
FINAL_REDIRECT=$(location_of "$CALLBACK_REDIRECT")
echo "Submitted code #1, app callback redirected to: $FINAL_REDIRECT"

echo
echo "=== 3. Load the real /wire-transfer page - should render, not redirect again ==="
WIRE_PAGE=$(mktemp)
curl -s -c "$JAR" -b "$JAR" -D "$WIRE_PAGE.headers" -o "$WIRE_PAGE" "$APP_BASE$FINAL_REDIRECT"
if grep -q "Wire transfer settings" "$WIRE_PAGE"; then
  echo ">>> /wire-transfer rendered successfully via a recovery code instead of OTP:"
  python3 -c "
import re
html = open('$WIRE_PAGE').read()
text = re.sub(r'<[^>]+>', ' ', html); text = re.sub(r'\s+', ' ', text)
i = text.find('Session ACR')
print('   ', text[i:i+80])
"
else
  echo ">>> Unexpected: /wire-transfer did not render (still being redirected?)"
  head -c 300 "$WIRE_PAGE"
fi
rm -f "$AUTH_REDIRECT" "$WIRE_REDIRECT" "$AUTH_REDIRECT2" "$FINAL_HEADERS" "$CALLBACK_REDIRECT" "$WIRE_PAGE" "$WIRE_PAGE.headers"
