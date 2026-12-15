#!/bin/bash
# Drives a SAML HTTP-Redirect AuthnRequest with a RequestedAuthnContext against
# kc-features-demo over plain curl, and reports whether the step-up OTP form was
# shown plus the AuthnContextClassRef the response assertion actually carries.
# Usage: ./saml-step-up-demo.sh silver   (or: gold)
set -uo pipefail

BASE=http://localhost:8080/realms/kc-features-demo
SSO_URL="$BASE/protocol/saml"
ACS_URL="http://localhost:4000/saml/acs"
ENTITY_ID="kc-saml-sp"
OTP_SECRET="BX3YRJ22AMR6RR2S"
LEVEL="${1:?usage: saml-step-up-demo.sh <silver|gold>}"

case "$LEVEL" in
  silver) ACR_URI="urn:oasis:names:tc:SAML:2.0:ac:classes:PasswordProtectedTransport" ;;
  gold)   ACR_URI="urn:oasis:names:tc:SAML:2.0:ac:classes:TimeSyncToken" ;;
  *) echo "unknown level: $LEVEL (expected silver or gold)"; exit 1 ;;
esac

JAR=$(mktemp)
AFTER_PW=$(mktemp)
trap 'rm -f "$JAR" "$AFTER_PW"' EXIT

echo "=== 1. Build and send a SAML AuthnRequest requesting RequestedAuthnContext=$ACR_URI ==="
REQUEST_XML=$(python3 - "$ACR_URI" "$SSO_URL" "$ACS_URL" "$ENTITY_ID" <<'PYEOF'
import sys, uuid, datetime
acr_uri, sso_url, acs_url, entity_id = sys.argv[1:5]
req_id = "_" + uuid.uuid4().hex
issue_instant = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
print(
    f'<samlp:AuthnRequest xmlns:samlp="urn:oasis:names:tc:SAML:2.0:protocol" '
    f'xmlns:saml="urn:oasis:names:tc:SAML:2.0:assertion" ID="{req_id}" Version="2.0" '
    f'IssueInstant="{issue_instant}" Destination="{sso_url}" '
    f'AssertionConsumerServiceURL="{acs_url}" '
    f'ProtocolBinding="urn:oasis:names:tc:SAML:2.0:bindings:HTTP-POST">'
    f'<saml:Issuer>{entity_id}</saml:Issuer>'
    f'<samlp:RequestedAuthnContext Comparison="exact">'
    f'<saml:AuthnContextClassRef>{acr_uri}</saml:AuthnContextClassRef>'
    f'</samlp:RequestedAuthnContext>'
    f'</samlp:AuthnRequest>',
    end="",
)
PYEOF
)

SAML_REQUEST_PARAM=$(python3 - "$REQUEST_XML" <<'PYEOF'
import sys, zlib, base64, urllib.parse
xml = sys.argv[1].encode()
co = zlib.compressobj(9, zlib.DEFLATED, -15)
deflated = co.compress(xml) + co.flush()
encoded = base64.b64encode(deflated).decode()
print(urllib.parse.quote(encoded, safe=""))
PYEOF
)

LOGIN_PAGE=$(curl -s -c "$JAR" -b "$JAR" "$SSO_URL?SAMLRequest=$SAML_REQUEST_PARAM&RelayState=saml-step-up-demo")
FORM_ACTION=$(echo "$LOGIN_PAGE" | grep -o 'action="[^"]*"' | head -1 | sed 's/action="//;s/"$//' | sed 's/&amp;/\&/g')

if [ -z "$FORM_ACTION" ]; then
  echo "ERROR: no login form found - got:"
  echo "$LOGIN_PAGE" | head -20
  exit 1
fi

echo "=== 2. POST username + password ==="
curl -s -c "$JAR" -b "$JAR" -o "$AFTER_PW" \
  --data-urlencode "username=alice" --data-urlencode "password=alice-password" --data-urlencode "login=Sign In" \
  "$FORM_ACTION"

RESPONSE_HTML="$AFTER_PW"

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
  AFTER_OTP=$(mktemp)
  trap 'rm -f "$JAR" "$AFTER_PW" "$AFTER_OTP"' EXIT
  curl -s -c "$JAR" -b "$JAR" -o "$AFTER_OTP" \
    --data-urlencode "otp=$OTP_CODE" "$OTP_FORM_ACTION"
  RESPONSE_HTML="$AFTER_OTP"
else
  echo ">>> No step-up: login completed with password alone"
fi

echo "=== 3. Extract and decode the SAMLResponse from the auto-submitting POST-binding page ==="
SAML_RESPONSE_B64=$(grep -o 'name="SAMLResponse" value="[^"]*"' "$RESPONSE_HTML" | sed 's/name="SAMLResponse" value="//;s/"$//' | sed 's/&#x2b;/+/g; s/&#x3d;/=/g; s/&#x2f;/\//g; s/&amp;/\&/g')

if [ -z "$SAML_RESPONSE_B64" ]; then
  echo "ERROR: no SAMLResponse found in final page - got:"
  cat "$RESPONSE_HTML" | head -40
  exit 1
fi

python3 -c "
import sys, base64, re
b64 = sys.argv[1]
b64 += '=' * (-len(b64) % 4)
xml = base64.b64decode(b64).decode('utf-8', errors='replace')
m = re.search(r'<[\w:]*AuthnContextClassRef>([^<]+)</[\w:]*AuthnContextClassRef>', xml)
print('AuthnContextClassRef in SAML response:', m.group(1) if m else '(not found)')
" "$SAML_RESPONSE_B64"
