#!/usr/bin/env bash
# Chapter 20: Organization -- one-shot runner mirroring README.md's numbered
# steps. Run from inside 20-organization/ after bringing up the stack:
#   podman-compose -f ../podman-compose.yml -f podman-compose.organization.yml up -d
set -euo pipefail

BASE="http://localhost:8080"
MAILPIT="http://localhost:8025"
REALM="kc-features-demo"

echo "== setup: point the realm's SMTP at Mailpit =="
ADMIN_TOKEN=$(curl -s -X POST "$BASE/realms/master/protocol/openid-connect/token" \
  -d grant_type=password -d client_id=admin-cli -d username=admin -d password=admin \
  | jq -r .access_token)
curl -s -X PUT "$BASE/admin/realms/$REALM" -H "Authorization: Bearer $ADMIN_TOKEN" -H "Content-Type: application/json" \
  -d '{"smtpServer": {"host": "mailpit", "port": "1025", "from": "noreply@kc-features-demo.local", "fromDisplayName": "Keycloak Features Demo", "auth": "false", "ssl": "false", "starttls": "false"}}' \
  -o /dev/null -w 'HTTP %{http_code}\n'

echo
echo "== 1. create the acme-corp organization =="
CREATE=$(curl -s -i -X POST "$BASE/admin/realms/$REALM/organizations" -H "Authorization: Bearer $ADMIN_TOKEN" -H "Content-Type: application/json" \
  -d '{"name": "acme-corp", "alias": "acme-corp", "domains": [{"name": "acme.example", "verified": true}], "enabled": true}')
echo "$CREATE" | head -2
ORG_ID=$(echo "$CREATE" | grep -i '^location' | sed 's#.*/##' | tr -d '\r')
echo "ORG_ID=$ORG_ID"

echo
echo "== 2. add an existing user (erin) as a member =="
ERIN_ID=$(curl -s "$BASE/admin/realms/$REALM/users?username=erin" -H "Authorization: Bearer $ADMIN_TOKEN" | jq -r '.[0].id')
curl -s -X POST "$BASE/admin/realms/$REALM/organizations/$ORG_ID/members" -H "Authorization: Bearer $ADMIN_TOKEN" -H "Content-Type: application/json" \
  -d "\"$ERIN_ID\"" -o /dev/null -w 'HTTP %{http_code}\n'
curl -s "$BASE/admin/realms/$REALM/organizations/$ORG_ID/members" -H "Authorization: Bearer $ADMIN_TOKEN" | jq '.[] | {username, email, membershipType}'

echo
echo "== 3. invite a brand-new user by email (ivan) =="
curl -s -X POST "$BASE/admin/realms/$REALM/organizations/$ORG_ID/members/invite-user" \
  -H "Authorization: Bearer $ADMIN_TOKEN" -F email=ivan@acme.example -F firstName=Ivan -F lastName=Acme \
  -o /dev/null -w 'HTTP %{http_code}\n'
sleep 2
MSG_ID=$(curl -s "$MAILPIT/api/v1/messages" | jq -r '.messages[] | select(.To[0].Address=="ivan@acme.example") | .ID' | head -1)
echo "Subject: $(curl -s "$MAILPIT/api/v1/message/$MSG_ID" | jq -r .Subject)"
LINK=$(curl -s "$MAILPIT/api/v1/message/$MSG_ID" | jq -r '.Text' | grep -oE 'http://[^ ]+' | head -1 | sed 's/&#61;/=/g; s/&amp;/\&/g')
echo "Link host+path: $(echo "$LINK" | sed -E 's#(\?.*)##')"
TOKEN_PARAM=$(echo "$LINK" | grep -oE 'token=[^&]+' | cut -d= -f2)
echo "Invite token payload: $(echo "$TOKEN_PARAM" | cut -d. -f2 | tr '_-' '/+' | base64 -d 2>/dev/null | jq -c '{typ, org_id, eml}')"

echo
echo "== 4. link external-issuer-demo to the org's domain =="
curl -s -X POST "$BASE/admin/realms/$REALM/organizations/$ORG_ID/identity-providers" \
  -H "Authorization: Bearer $ADMIN_TOKEN" -H "Content-Type: application/json" \
  -d "external-issuer-demo" -o /dev/null -w 'HTTP %{http_code}\n'

curl -s "$BASE/admin/realms/$REALM/identity-provider/instances/external-issuer-demo" -H "Authorization: Bearer $ADMIN_TOKEN" > /tmp/ch20-idp.json
python3 -c "
import json
d = json.load(open('/tmp/ch20-idp.json'))
d['config']['kc.org.domain'] = 'acme.example'
d['config']['kc.org.broker.redirect.mode.email-matches'] = 'true'
json.dump(d, open('/tmp/ch20-idp-updated.json', 'w'))
"
curl -s -X PUT "$BASE/admin/realms/$REALM/identity-provider/instances/external-issuer-demo" \
  -H "Authorization: Bearer $ADMIN_TOKEN" -H "Content-Type: application/json" \
  -d @/tmp/ch20-idp-updated.json -o /dev/null -w 'HTTP %{http_code}\n'

echo
echo "== 5. erin (has a local password) is NOT force-redirected =="
CV="testverifiercode1234567890123456789012345"
CC=$(python3 -c "import hashlib, base64; print(base64.urlsafe_b64encode(hashlib.sha256(b'$CV').digest()).decode().rstrip('='))")
curl -s -o /dev/null -D - "$BASE/realms/$REALM/protocol/openid-connect/auth?client_id=kc-basics-client&redirect_uri=$BASE/realms/$REALM/account/&response_type=code&scope=openid&login_hint=erin@kc-features-demo.local&code_challenge=$CC&code_challenge_method=S256" | grep -E "^HTTP|^location" -i

echo
echo "== 6. a credential-less member (heidi) IS redirected to the linked IdP =="
HEIDI=$(curl -s -i -X POST "$BASE/admin/realms/$REALM/users" -H "Authorization: Bearer $ADMIN_TOKEN" -H "Content-Type: application/json" \
  -d '{"username": "heidi", "email": "heidi@acme.example", "emailVerified": true, "enabled": true, "firstName": "Heidi", "lastName": "Acme"}')
HEIDI_ID=$(echo "$HEIDI" | grep -i '^location' | sed 's#.*/##' | tr -d '\r')
curl -s -X POST "$BASE/admin/realms/$REALM/organizations/$ORG_ID/members" -H "Authorization: Bearer $ADMIN_TOKEN" -H "Content-Type: application/json" \
  -d "\"$HEIDI_ID\"" -o /dev/null -w 'member add HTTP %{http_code}\n'

curl -s -o /dev/null -D - "$BASE/realms/$REALM/protocol/openid-connect/auth?client_id=kc-basics-client&redirect_uri=$BASE/realms/$REALM/account/&response_type=code&scope=openid&login_hint=heidi@acme.example&code_challenge=$CC&code_challenge_method=S256" | grep -E "^HTTP|^location" -i
