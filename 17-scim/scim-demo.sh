#!/usr/bin/env bash
# Chapter 17: Native SCIM 2.0 API -- one-shot runner mirroring README.md's
# numbered steps. Run from inside 17-scim/ after bringing up the stack:
#   podman-compose -f ../podman-compose.yml -f podman-compose.scim.yml up -d
set -euo pipefail

BASE="http://localhost:8080"
REALM="kc-features-demo"
CLIENT_ID="kc-scim-client"
CLIENT_SECRET="kc-scim-client-secret"
SCIM="$BASE/realms/$REALM/scim/v2"

echo "== 1. get kc-scim-client bearer token =="
SCIM_TOKEN=$(curl -s -X POST "$BASE/realms/$REALM/protocol/openid-connect/token" \
  -d grant_type=client_credentials -d client_id="$CLIENT_ID" -d client_secret="$CLIENT_SECRET" \
  | jq -r .access_token)
echo "access_token acquired (${#SCIM_TOKEN} chars)"

echo
echo "== 2. ServiceProviderConfig =="
curl -s "$SCIM/ServiceProviderConfig" -H "Authorization: Bearer $SCIM_TOKEN" | jq

echo
echo "== 3. create user carol =="
CREATE_USER=$(curl -s -X POST "$SCIM/Users" -H "Authorization: Bearer $SCIM_TOKEN" -H "Content-Type: application/scim+json" \
  -d '{
    "schemas": ["urn:ietf:params:scim:schemas:core:2.0:User"],
    "userName": "carol",
    "name": {"givenName": "Carol", "familyName": "Scim"},
    "emails": [{"value": "carol@kc-features-demo.local", "type": "work", "primary": true}],
    "active": true
  }')
echo "$CREATE_USER" | jq
CAROL_ID=$(echo "$CREATE_USER" | jq -r .id)

echo
echo "== 4. list users filtered by userName =="
curl -s -G "$SCIM/Users" -H "Authorization: Bearer $SCIM_TOKEN" --data-urlencode 'filter=userName eq "carol"' | jq

echo
echo "== 5. PATCH user: update attribute =="
curl -s -X PATCH "$SCIM/Users/$CAROL_ID" -H "Authorization: Bearer $SCIM_TOKEN" -H "Content-Type: application/scim+json" \
  -d '{
    "schemas": ["urn:ietf:params:scim:api:messages:2.0:PatchOp"],
    "Operations": [
      {"op": "replace", "path": "name.familyName", "value": "Scimerton"},
      {"op": "replace", "path": "title", "value": "Provisioned via SCIM"}
    ]
  }' | jq

echo
echo "== 6. password cannot be set/updated via SCIM =="
curl -s -X PATCH "$SCIM/Users/$CAROL_ID" -H "Authorization: Bearer $SCIM_TOKEN" -H "Content-Type: application/scim+json" \
  -d '{
    "schemas": ["urn:ietf:params:scim:api:messages:2.0:PatchOp"],
    "Operations": [
      {"op": "replace", "path": "password", "value": "SuperSecret123!"}
    ]
  }' | jq
echo "attempting login with the 'set' password (expected: fails, no credential was created)"
curl -s -X POST "$BASE/realms/$REALM/protocol/openid-connect/token" \
  -d grant_type=password -d client_id=kc-basics-client -d username=carol -d password=SuperSecret123! \
  -w '\nHTTP %{http_code}\n'

echo
echo "== 7. group: members cannot be set at creation time =="
BOB_ID=$(curl -s -G "$SCIM/Users" -H "Authorization: Bearer $SCIM_TOKEN" --data-urlencode 'filter=userName eq "bob"' | jq -r '.Resources[0].id')
ALICE_ID=$(curl -s -G "$SCIM/Users" -H "Authorization: Bearer $SCIM_TOKEN" --data-urlencode 'filter=userName eq "alice"' | jq -r '.Resources[0].id')
curl -s -X POST "$SCIM/Groups" -H "Authorization: Bearer $SCIM_TOKEN" -H "Content-Type: application/scim+json" \
  -d "{\"schemas\":[\"urn:ietf:params:scim:schemas:core:2.0:Group\"],\"displayName\":\"scim-provisioned-team-fail\",\"members\":[{\"value\":\"$BOB_ID\"}]}" | jq

echo "create group with displayName only"
CREATE_GROUP=$(curl -s -X POST "$SCIM/Groups" -H "Authorization: Bearer $SCIM_TOKEN" -H "Content-Type: application/scim+json" \
  -d '{"schemas":["urn:ietf:params:scim:schemas:core:2.0:Group"],"displayName":"scim-provisioned-team"}')
echo "$CREATE_GROUP" | jq
GROUP_ID=$(echo "$CREATE_GROUP" | jq -r .id)

echo
echo "== 8. PATCH group: add multivalued members =="
curl -s -X PATCH "$SCIM/Groups/$GROUP_ID" -H "Authorization: Bearer $SCIM_TOKEN" -H "Content-Type: application/scim+json" \
  -d "{
    \"schemas\": [\"urn:ietf:params:scim:api:messages:2.0:PatchOp\"],
    \"Operations\": [
      {\"op\": \"add\", \"path\": \"members\", \"value\": [{\"value\": \"$BOB_ID\"}, {\"value\": \"$ALICE_ID\"}]}
    ]
  }" | jq

echo
echo "== 9. GET group with members explicitly requested, and list groups =="
curl -s "$SCIM/Groups/$GROUP_ID?attributes=displayName,members" -H "Authorization: Bearer $SCIM_TOKEN" | jq
curl -s "$SCIM/Groups" -H "Authorization: Bearer $SCIM_TOKEN" | jq

echo
echo "Done. See README.md for commentary on each step's output."
