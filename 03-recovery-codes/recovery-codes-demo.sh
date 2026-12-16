#!/bin/bash
# Drives Recovery Authentication Codes end-to-end against kc-features-demo over
# plain curl + the admin REST API:
#   1. Forces alice through the CONFIGURE_RECOVERY_AUTHN_CODES required action,
#      capturing the 12 generated codes from the setup page.
#   2. Logs in requesting acr_values=gold, picks "Recovery Authentication Code"
#      via "Try Another Way" instead of OTP, and consumes code #1.
#   3. Attempts a second gold login reusing the now-consumed code #1, and shows
#      it rejected (re-prompting for code #2).
# Usage: ./recovery-codes-demo.sh
set -uo pipefail

BASE=http://localhost:8080/realms/kc-features-demo
ADMIN_BASE=http://localhost:8080/admin/realms/kc-features-demo
CLIENT_ID=kc-basics-client
REDIRECT_URI="http://localhost:8080/realms/kc-features-demo/account/"
CODE_VERIFIER="abcdefghij0123456789ABCDEFGHIJ0123456789abc"
CODE_CHALLENGE=$(printf '%s' "$CODE_VERIFIER" | openssl dgst -binary -sha256 | openssl base64 -A | tr '+/' '-_' | tr -d '=')
REDIRECT_URI_ENC=$(python3 -c "import urllib.parse,sys;print(urllib.parse.quote(sys.argv[1]))" "$REDIRECT_URI")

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

extract_code() {
  grep -oi "code=[^&[:space:]]*" | tail -1 | sed 's/code=//' | tr -d '\r'
}

id_token_acr() {
  python3 -c "
import json, sys, base64
d = json.load(sys.stdin)
if 'error' in d:
    print('TOKEN ERROR:', d); sys.exit(1)
p = d['id_token'].split('.')[1]
p += '=' * (-len(p) % 4)
print(json.loads(base64.urlsafe_b64decode(p)).get('acr'))
"
}

exchange_code() {
  curl -s -X POST "$BASE/protocol/openid-connect/token" \
    -d "grant_type=authorization_code" -d "client_id=$CLIENT_ID" -d "code=$1" \
    -d "redirect_uri=$REDIRECT_URI" -d "code_verifier=$CODE_VERIFIER"
}

echo "=== 0. Admin: force alice through Configure Recovery Codes, and ensure the realm's"
echo "    browser-step-up 'gold' subflow offers Recovery Code Form as an OTP alternative ==="
ADMIN_TOKEN=$(curl -s -X POST "http://localhost:8080/realms/master/protocol/openid-connect/token" \
  -d grant_type=password -d client_id=admin-cli -d username=admin -d password=admin \
  | python3 -c "import json,sys;print(json.load(sys.stdin)['access_token'])")
ALICE_ID=$(curl -s "$ADMIN_BASE/users?username=alice" -H "Authorization: Bearer $ADMIN_TOKEN" \
  | python3 -c "import json,sys;print(json.load(sys.stdin)[0]['id'])")
curl -s -o /dev/null -X PUT "$ADMIN_BASE/users/$ALICE_ID" \
  -H "Authorization: Bearer $ADMIN_TOKEN" -H "Content-Type: application/json" \
  -d '{"requiredActions":["CONFIGURE_RECOVERY_AUTHN_CODES"]}'

JAR_SETUP=$(mktemp)
P1=$(mktemp); P2=$(mktemp)
trap 'rm -f "$JAR_SETUP" "$P1" "$P2"' EXIT

AUTH_URL="$BASE/protocol/openid-connect/auth?client_id=$CLIENT_ID&redirect_uri=$REDIRECT_URI_ENC&response_type=code&scope=openid&code_challenge=$CODE_CHALLENGE&code_challenge_method=S256"
LOGIN_PAGE=$(curl -s -c "$JAR_SETUP" -b "$JAR_SETUP" "$AUTH_URL")
FORM_ACTION=$(echo "$LOGIN_PAGE" | grep -o 'action="[^"]*"' | head -1 | sed 's/action="//;s/"$//' | sed 's/&amp;/\&/g')
curl -s -c "$JAR_SETUP" -b "$JAR_SETUP" -D - -o "$P1" \
  --data-urlencode "username=alice" --data-urlencode "password=alice-password" --data-urlencode "login=Sign In" \
  "$FORM_ACTION" > /tmp/recovery-demo-headers.txt
REQUIRED_ACTION_URL=$(grep -i '^Location:' /tmp/recovery-demo-headers.txt | sed 's/Location: //' | tr -d '\r')
curl -s -c "$JAR_SETUP" -b "$JAR_SETUP" -o "$P2" "$REQUIRED_ACTION_URL"

SETUP_ACTION=$(form_action_by_id "$P2" "kc-recovery-codes-settings-form")
CODES=$(html_attr "$P2" 'name="generatedRecoveryAuthnCodes"[^>]*value="([^"]*)"')
GENERATED_AT=$(html_attr "$P2" 'name="generatedAt"[^>]*value="([^"]*)"')
USER_LABEL=$(html_attr "$P2" 'name="userLabel"[^>]*value="([^"]*)"')
echo "Generated 12 recovery codes for alice:"
echo "$CODES" | tr ',' '\n' | nl -ba
CODE_1=$(echo "$CODES" | cut -d, -f1)

curl -s -c "$JAR_SETUP" -b "$JAR_SETUP" -o /dev/null \
  --data-urlencode "generatedRecoveryAuthnCodes=$CODES" \
  --data-urlencode "generatedAt=$GENERATED_AT" \
  --data-urlencode "userLabel=$USER_LABEL" \
  --data-urlencode "kcRecoveryCodesConfirmationCheck=on" \
  --data-urlencode "login=Complete setup" \
  "$SETUP_ACTION"
echo ">>> Recovery codes credential saved"
echo

login_until_credential_choice() { # writes the "pick a credential" page to $2, using jar $1
  local jar="$1" out="$2"
  local auth_url="$BASE/protocol/openid-connect/auth?client_id=$CLIENT_ID&redirect_uri=$REDIRECT_URI_ENC&response_type=code&scope=openid&acr_values=gold&code_challenge=$CODE_CHALLENGE&code_challenge_method=S256"
  local login_page pw_action try_action
  login_page=$(curl -s -c "$jar" -b "$jar" "$auth_url")
  pw_action=$(echo "$login_page" | grep -o 'action="[^"]*"' | head -1 | sed 's/action="//;s/"$//' | sed 's/&amp;/\&/g')
  local after_pw; after_pw=$(mktemp)
  curl -s -c "$jar" -b "$jar" -o "$after_pw" \
    --data-urlencode "username=alice" --data-urlencode "password=alice-password" --data-urlencode "login=Sign In" \
    "$pw_action"
  try_action=$(form_action_by_id "$after_pw" "kc-select-try-another-way-form")
  curl -s -c "$jar" -b "$jar" -o "$out" --data-urlencode "tryAnotherWay=on" "$try_action"
  rm -f "$after_pw"
}

pick_recovery_code_form() { # jar, choice-page -> writes recovery-code-input page to $3
  local jar="$1" choice_page="$2" out="$3"
  local select_action exec_id
  select_action=$(form_action_by_id "$choice_page" "kc-select-credential-form")
  exec_id=$(python3 -c "
import re
html = open('$choice_page').read()
# each <li> holds one <form id=kc-select-credential-form> (with the execution id)
# immediately followed by a block naming the credential option
for li in re.findall(r'<li[^>]*>.*?</li>', html, re.S):
    if 'Recovery Authentication Code' in li:
        m = re.search(r'name=\"authenticationExecution\" value=\"([^\"]*)\"', li)
        if m:
            print(m.group(1)); break
")
  curl -s -c "$jar" -b "$jar" -o "$out" --data-urlencode "authenticationExecution=$exec_id" "$select_action"
}

echo "=== 1. Login requesting acr_values=gold, choosing Recovery Authentication Code over OTP ==="
JAR_A=$(mktemp); CHOICE_A=$(mktemp); RECOV_A=$(mktemp)
login_until_credential_choice "$JAR_A" "$CHOICE_A"
pick_recovery_code_form "$JAR_A" "$CHOICE_A" "$RECOV_A"
echo "Server prompts for: $(python3 -c "
import re
html = open('$RECOV_A').read()
text = re.sub(r'<[^>]+>', ' ', html); text = re.sub(r'\s+', ' ', text)
i = text.find('Recovery code #')
print(text[i:i+16])
")"
RECOV_ACTION_A=$(form_action_by_id "$RECOV_A" "kc-recovery-code-login-form")
HEADERS_A=$(mktemp)
curl -s -c "$JAR_A" -b "$JAR_A" -D "$HEADERS_A" -o /dev/null \
  --data-urlencode "recoveryCodeInput=$CODE_1" --data-urlencode "login=Sign In" "$RECOV_ACTION_A"
AUTH_CODE_A=$(grep -i '^Location:' "$HEADERS_A" | extract_code)
TOKEN_A=$(exchange_code "$AUTH_CODE_A")
echo "Submitted code #1 ($CODE_1) -> id_token acr claim: $(echo "$TOKEN_A" | id_token_acr)"
echo

echo "=== 2. Second gold login, reusing the now-consumed code #1 ==="
JAR_B=$(mktemp); CHOICE_B=$(mktemp); RECOV_B=$(mktemp)
login_until_credential_choice "$JAR_B" "$CHOICE_B"
pick_recovery_code_form "$JAR_B" "$CHOICE_B" "$RECOV_B"
echo "Server prompts for: $(python3 -c "
import re
html = open('$RECOV_B').read()
text = re.sub(r'<[^>]+>', ' ', html); text = re.sub(r'\s+', ' ', text)
i = text.find('Recovery code #')
print(text[i:i+16])
")"
RECOV_ACTION_B=$(form_action_by_id "$RECOV_B" "kc-recovery-code-login-form")
REPLAY_OUT=$(mktemp)
curl -s -c "$JAR_B" -b "$JAR_B" -o "$REPLAY_OUT" \
  --data-urlencode "recoveryCodeInput=$CODE_1" --data-urlencode "login=Sign In" "$RECOV_ACTION_B"
echo "Replaying code #1 ($CODE_1) -> $(python3 -c "
import re
html = open('$REPLAY_OUT').read()
text = re.sub(r'<[^>]+>', ' ', html); text = re.sub(r'\s+', ' ', text)
i = text.find('Invalid recovery authentication code')
print(text[i:i+37] if i >= 0 else 'accepted (unexpected)')
")"

rm -f "$JAR_A" "$CHOICE_A" "$RECOV_A" "$HEADERS_A" "$JAR_B" "$CHOICE_B" "$RECOV_B" "$REPLAY_OUT"
