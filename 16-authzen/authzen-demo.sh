#!/bin/bash
set -euo pipefail

BASE="http://localhost:8080"
REALM="kc-features-demo"
CLIENT_ID="kc-authzen-pdp"
CLIENT_SECRET="kc-authzen-pdp-secret"

section() { echo; echo "=== $1 ==="; }

section "0. One-time setup: configure Authorization Services on kc-authzen-pdp"

ADMIN_TOKEN=$(curl -s -X POST "$BASE/realms/master/protocol/openid-connect/token" \
  -d grant_type=password -d client_id=admin-cli -d username=admin -d password=admin \
  | jq -r .access_token)

CID=$(curl -s -H "Authorization: Bearer $ADMIN_TOKEN" \
  "$BASE/admin/realms/$REALM/clients?clientId=$CLIENT_ID" | jq -r '.[0].id')
echo "kc-authzen-pdp internal client id: $CID"

AUTHZ="$BASE/admin/realms/$REALM/clients/$CID/authz/resource-server"

echo "-- scopes: read, approve --"
curl -s -o /dev/null -w "create scope 'read'    -> HTTP %{http_code}\n" -X POST "$AUTHZ/scope" \
  -H "Authorization: Bearer $ADMIN_TOKEN" -H "Content-Type: application/json" -d '{"name":"read"}'
curl -s -o /dev/null -w "create scope 'approve' -> HTTP %{http_code}\n" -X POST "$AUTHZ/scope" \
  -H "Authorization: Bearer $ADMIN_TOKEN" -H "Content-Type: application/json" -d '{"name":"approve"}'

echo "-- resource: quarterly-report (type=document, scopes=read+approve) --"
curl -s -o /dev/null -w "create resource 'quarterly-report' -> HTTP %{http_code}\n" -X POST "$AUTHZ/resource" \
  -H "Authorization: Bearer $ADMIN_TOKEN" -H "Content-Type: application/json" \
  -d '{"name":"quarterly-report","type":"document","scopes":[{"name":"read"},{"name":"approve"}]}'

echo "-- role policies: kc-user-policy (role kc-user), kc-admin-policy (role kc-admin) --"
curl -s -o /dev/null -w "create kc-user-policy  -> HTTP %{http_code}\n" -X POST "$AUTHZ/policy/role" \
  -H "Authorization: Bearer $ADMIN_TOKEN" -H "Content-Type: application/json" \
  -d '{"name":"kc-user-policy","roles":[{"id":"kc-user"}]}'
curl -s -o /dev/null -w "create kc-admin-policy -> HTTP %{http_code}\n" -X POST "$AUTHZ/policy/role" \
  -H "Authorization: Bearer $ADMIN_TOKEN" -H "Content-Type: application/json" \
  -d '{"name":"kc-admin-policy","roles":[{"id":"kc-admin"}]}'

echo "-- scope permissions: read-document-permission (kc-user-policy), approve-document-permission (kc-admin-policy) --"
curl -s -o /dev/null -w "create read-document-permission    -> HTTP %{http_code}\n" -X POST "$AUTHZ/permission/scope" \
  -H "Authorization: Bearer $ADMIN_TOKEN" -H "Content-Type: application/json" \
  -d '{"name":"read-document-permission","resources":["quarterly-report"],"scopes":["read"],"policies":["kc-user-policy"],"decisionStrategy":"AFFIRMATIVE"}'
curl -s -o /dev/null -w "create approve-document-permission -> HTTP %{http_code}\n" -X POST "$AUTHZ/permission/scope" \
  -H "Authorization: Bearer $ADMIN_TOKEN" -H "Content-Type: application/json" \
  -d '{"name":"approve-document-permission","resources":["quarterly-report"],"scopes":["approve"],"policies":["kc-admin-policy"],"decisionStrategy":"AFFIRMATIVE"}'

section "1. AuthZEN discovery document"
curl -s "$BASE/realms/$REALM/.well-known/authzen-configuration" | jq

section "2. Get kc-authzen-pdp's own bearer token (client_credentials grant)"
PDP_TOKEN=$(curl -s -X POST "$BASE/realms/$REALM/protocol/openid-connect/token" \
  -d grant_type=client_credentials -d client_id="$CLIENT_ID" -d client_secret="$CLIENT_SECRET" \
  | jq -r .access_token)
echo "access_token acquired (${#PDP_TOKEN} chars)"

section "3. ALLOW -- can alice (kc-admin + kc-user) approve the quarterly-report?"
curl -s -X POST "$BASE/realms/$REALM/authzen/access/v1/evaluation" \
  -H "Authorization: Bearer $PDP_TOKEN" -H "Content-Type: application/json" \
  -H "X-Request-ID: ch16-allow-demo" \
  -d '{
    "subject": {"type": "user", "id": "username:alice"},
    "resource": {"type": "document", "id": "quarterly-report"},
    "action": {"name": "approve"}
  }' -w '\nHTTP %{http_code}\n'

section "4. DENY -- can bob (kc-user only) approve the quarterly-report?"
curl -s -X POST "$BASE/realms/$REALM/authzen/access/v1/evaluation" \
  -H "Authorization: Bearer $PDP_TOKEN" -H "Content-Type: application/json" \
  -H "X-Request-ID: ch16-deny-demo" \
  -d '{
    "subject": {"type": "user", "id": "username:bob"},
    "resource": {"type": "document", "id": "quarterly-report"},
    "action": {"name": "approve"}
  }' -w '\nHTTP %{http_code}\n'

section "5. Batch (Evaluations API) -- alice: read AND approve"
curl -s -X POST "$BASE/realms/$REALM/authzen/access/v1/evaluations" \
  -H "Authorization: Bearer $PDP_TOKEN" -H "Content-Type: application/json" \
  -d '{
    "subject": {"type": "user", "id": "username:alice"},
    "resource": {"type": "document", "id": "quarterly-report"},
    "evaluations": [
      {"action": {"name": "read"}},
      {"action": {"name": "approve"}}
    ]
  }' | jq

section "6. Batch (Evaluations API) -- bob: read AND approve"
curl -s -X POST "$BASE/realms/$REALM/authzen/access/v1/evaluations" \
  -H "Authorization: Bearer $PDP_TOKEN" -H "Content-Type: application/json" \
  -d '{
    "subject": {"type": "user", "id": "username:bob"},
    "resource": {"type": "document", "id": "quarterly-report"},
    "evaluations": [
      {"action": {"name": "read"}},
      {"action": {"name": "approve"}}
    ]
  }' | jq

section "7. A user's own access token is rejected on 26.8+ (confidential-client-only requirement)"
USER_TOKEN=$(curl -s -X POST "$BASE/realms/$REALM/protocol/openid-connect/token" \
  -d grant_type=password -d client_id=kc-basics-client -d username=alice -d password=alice-password \
  | jq -r .access_token)
curl -s -X POST "$BASE/realms/$REALM/authzen/access/v1/evaluation" \
  -H "Authorization: Bearer $USER_TOKEN" -H "Content-Type: application/json" \
  -d '{
    "subject": {"type": "user", "id": "username:alice"},
    "resource": {"type": "document", "id": "quarterly-report"},
    "action": {"name": "approve"}
  }' -w '\nHTTP %{http_code}\n'
