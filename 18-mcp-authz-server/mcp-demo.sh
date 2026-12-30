#!/usr/bin/env bash
# Chapter 18: MCP Authorization Server support -- one-shot runner mirroring
# README.md's numbered steps. Run from inside 18-mcp-authz-server/ after
# bringing up the stack:
#   podman-compose -f ../podman-compose.yml -f podman-compose.mcp.yml up -d
set -euo pipefail

BASE="http://localhost:8080/realms/kc-features-demo"
CLIENT_ID="kc-mcp-client"
REDIRECT_URI="https://mcp-client-demo.local/callback"
RESOURCE="https://mcp-server-demo.local/mcp"

extract_code() {
  python3 -c "
import sys, urllib.parse
loc = sys.stdin.read().split(': ', 1)[1]
print(urllib.parse.parse_qs(urllib.parse.urlparse(loc).query)['code'][0])
"
}
urlenc() { python3 -c "import urllib.parse,sys; print(urllib.parse.quote(sys.argv[1], safe=''))" "$1"; }

echo "== 1. baseline (2025-03-26): Authorization Code + PKCE, MCP-shaped scopes =="
CODE_VERIFIER="base-line-pkce-verifier-0123456789ABCDEFGHIJ"
CODE_CHALLENGE=$(printf '%s' "$CODE_VERIFIER" | openssl dgst -binary -sha256 | openssl base64 -A | tr '+/' '-_' | tr -d '=')
JAR=$(mktemp)
AUTH_URL="$BASE/protocol/openid-connect/auth?client_id=$CLIENT_ID&response_type=code&redirect_uri=$(urlenc "$REDIRECT_URI")&scope=$(urlenc "openid mcp:tools mcp:resources mcp:prompts")&code_challenge=$CODE_CHALLENGE&code_challenge_method=S256"
curl -s -L -c "$JAR" -b "$JAR" -o /tmp/mcp_baseline_login.html "$AUTH_URL"
FORM_ACTION=$(grep -o 'action="[^"]*"' /tmp/mcp_baseline_login.html | head -1 | sed 's/action="//;s/"$//' | sed 's/\&amp;/\&/g')
CODE=$(curl -s --max-redirs 0 -c "$JAR" -b "$JAR" -D - -o /dev/null \
  --data-urlencode "username=bob" --data-urlencode "password=bob-password" --data-urlencode "login=Sign In" \
  "$FORM_ACTION" | grep -i "^location" | extract_code)
rm -f "$JAR"
curl -s -X POST "$BASE/protocol/openid-connect/token" \
  -d grant_type=authorization_code -d client_id="$CLIENT_ID" -d code="$CODE" \
  --data-urlencode "redirect_uri=$REDIRECT_URI" -d code_verifier="$CODE_VERIFIER" -w '\nHTTP %{http_code}\n'

echo
echo "== 2. Resource Indicators (RFC 8707): narrow the audience =="
CODE_VERIFIER="resource-indicator-pkce-verifier-01234567890"
CODE_CHALLENGE=$(printf '%s' "$CODE_VERIFIER" | openssl dgst -binary -sha256 | openssl base64 -A | tr '+/' '-_' | tr -d '=')
JAR=$(mktemp)
AUTH_URL="$BASE/protocol/openid-connect/auth?client_id=$CLIENT_ID&response_type=code&redirect_uri=$(urlenc "$REDIRECT_URI")&scope=$(urlenc "openid mcp:tools")&code_challenge=$CODE_CHALLENGE&code_challenge_method=S256&resource=$(urlenc "$RESOURCE")"
curl -s -L -c "$JAR" -b "$JAR" -o /tmp/mcp_ri_login.html "$AUTH_URL"
FORM_ACTION=$(grep -o 'action="[^"]*"' /tmp/mcp_ri_login.html | head -1 | sed 's/action="//;s/"$//' | sed 's/\&amp;/\&/g')
CODE=$(curl -s --max-redirs 0 -c "$JAR" -b "$JAR" -D - -o /dev/null \
  --data-urlencode "username=bob" --data-urlencode "password=bob-password" --data-urlencode "login=Sign In" \
  "$FORM_ACTION" | grep -i "^location" | extract_code)
rm -f "$JAR"
curl -s -X POST "$BASE/protocol/openid-connect/token" \
  -d grant_type=authorization_code -d client_id="$CLIENT_ID" -d code="$CODE" \
  --data-urlencode "redirect_uri=$REDIRECT_URI" -d code_verifier="$CODE_VERIFIER" \
  --data-urlencode "resource=$RESOURCE" -w '\nHTTP %{http_code}\n'

echo
echo "== 3. Resource Indicators: unrecognized resource is rejected =="
RESOURCE_BAD="https://evil-server.example/mcp"
CODE_VERIFIER="mismatch-pkce-verifier-0123456789ABCDEFGHIJ"
CODE_CHALLENGE=$(printf '%s' "$CODE_VERIFIER" | openssl dgst -binary -sha256 | openssl base64 -A | tr '+/' '-_' | tr -d '=')
JAR=$(mktemp)
AUTH_URL="$BASE/protocol/openid-connect/auth?client_id=$CLIENT_ID&response_type=code&redirect_uri=$(urlenc "$REDIRECT_URI")&scope=$(urlenc "openid mcp:tools")&code_challenge=$CODE_CHALLENGE&code_challenge_method=S256&resource=$(urlenc "$RESOURCE_BAD")"
curl -s -L -c "$JAR" -b "$JAR" -o /tmp/mcp_mismatch_login.html "$AUTH_URL"
FORM_ACTION=$(grep -o 'action="[^"]*"' /tmp/mcp_mismatch_login.html | head -1 | sed 's/action="//;s/"$//' | sed 's/\&amp;/\&/g')
CODE=$(curl -s --max-redirs 0 -c "$JAR" -b "$JAR" -D - -o /dev/null \
  --data-urlencode "username=bob" --data-urlencode "password=bob-password" --data-urlencode "login=Sign In" \
  "$FORM_ACTION" | grep -i "^location" | extract_code)
rm -f "$JAR"
curl -s -X POST "$BASE/protocol/openid-connect/token" \
  -d grant_type=authorization_code -d client_id="$CLIENT_ID" -d code="$CODE" \
  --data-urlencode "redirect_uri=$REDIRECT_URI" -d code_verifier="$CODE_VERIFIER" \
  --data-urlencode "resource=$RESOURCE_BAD" -w '\nHTTP %{http_code}\n'

echo
echo "== 4. CIMD: fetch the Client ID Metadata Document =="
curl -s http://localhost:8091/mcp-client.json
echo

echo
echo "== 5. CIMD: log in with client_id set to that URL =="
CLIENT_ID_URL="http://mcp-client-metadata:8000/mcp-client.json"
CLIENT_ID_URL_ENC=$(urlenc "$CLIENT_ID_URL")
CODE_VERIFIER="cimd-demo-pkce-verifier-0123456789ABCDEFGHIJ"
CODE_CHALLENGE=$(printf '%s' "$CODE_VERIFIER" | openssl dgst -binary -sha256 | openssl base64 -A | tr '+/' '-_' | tr -d '=')
JAR=$(mktemp)
AUTH_URL="$BASE/protocol/openid-connect/auth?client_id=$CLIENT_ID_URL_ENC&response_type=code&redirect_uri=$(urlenc "$REDIRECT_URI")&scope=openid&code_challenge=$CODE_CHALLENGE&code_challenge_method=S256"
curl -s -L -c "$JAR" -b "$JAR" -o /tmp/mcp_cimd_login.html "$AUTH_URL"
FORM_ACTION=$(grep -o 'action="[^"]*"' /tmp/mcp_cimd_login.html | head -1 | sed 's/action="//;s/"$//' | sed 's/\&amp;/\&/g')
# Don't follow this redirect blindly: on a repeat run (bob already consented) it goes
# straight to the (unresolvable, deliberately fake) redirect_uri with the code attached;
# only on a first run does it go to the (resolvable, on localhost) consent page.
LOGIN_LOCATION=$(curl -s --max-redirs 0 -c "$JAR" -b "$JAR" -D - -o /dev/null \
  --data-urlencode "username=bob" --data-urlencode "password=bob-password" --data-urlencode "login=Sign In" \
  "$FORM_ACTION" | grep -i "^location" )
if echo "$LOGIN_LOCATION" | grep -q "code="; then
  CODE=$(echo "$LOGIN_LOCATION" | extract_code)
else
  CONSENT_URL=$(echo "$LOGIN_LOCATION" | sed 's/^[Ll]ocation: //' | tr -d '\r')
  curl -s -L -c "$JAR" -b "$JAR" -o /tmp/mcp_cimd_consent.html "$CONSENT_URL"
  CONSENT_ACTION=$(grep -o 'action="[^"]*"' /tmp/mcp_cimd_consent.html | head -1 | sed 's/action="//;s/"$//' | sed 's/\&amp;/\&/g')
  CODE=$(curl -s --max-redirs 0 -c "$JAR" -b "$JAR" -D - -o /dev/null \
    --data-urlencode "accept=Yes" "http://localhost:8080${CONSENT_ACTION}" | grep -i "^location" | extract_code)
fi
rm -f "$JAR"
curl -s -X POST "$BASE/protocol/openid-connect/token" \
  -d grant_type=authorization_code -d client_id="$CLIENT_ID_URL" -d code="$CODE" \
  --data-urlencode "redirect_uri=$REDIRECT_URI" -d code_verifier="$CODE_VERIFIER" -w '\nHTTP %{http_code}\n'

echo
echo "== 6. confirm the dynamically-created CIMD client via admin REST =="
ADMIN_TOKEN=$(curl -s -X POST http://localhost:8080/realms/master/protocol/openid-connect/token \
  -d grant_type=password -d client_id=admin-cli -d username=admin -d password=admin \
  | python3 -c "import sys,json; print(json.load(sys.stdin)['access_token'])")
curl -s "http://localhost:8080/admin/realms/kc-features-demo/clients?clientId=$CLIENT_ID_URL_ENC" \
  -H "Authorization: Bearer $ADMIN_TOKEN" | python3 -m json.tool
