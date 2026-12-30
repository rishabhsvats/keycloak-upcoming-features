#!/bin/bash
# Drives Keycloak's SSF (Shared Signals Framework) Transmitter end-to-end
# against kc-features-demo's kc-ssf-receiver client:
#   1. One-time setup: assigns the auto-created ssf.read/ssf.manage optional
#      client scopes to kc-ssf-receiver (they can't be declared in the realm
#      export - see README).
#   2. Fetches the SSF discovery document.
#   3. Gets a client-credentials token for kc-ssf-receiver and registers a
#      POLL stream (RFC 8936) for the CAEP session-revoked event.
#   4. Logs alice in (password + OTP) and explicitly subscribes her as an
#      SSF subject (the realm's default_subjects policy is NONE).
#   5. Logs alice out -- the underlying action the session-revoked event
#      reports on.
#   6. Polls the stream and shows the signed SET that was enqueued.
#   7. Verifies the SET's RS256 signature against the realm's JWKS and
#      decodes its payload.
#   8. Acks the SET and polls again to show the queue is now empty.
# Usage: ./ssf-transmitter-demo.sh
set -uo pipefail

BASE=http://localhost:8080/realms/kc-features-demo
ADMIN_BASE=http://localhost:8080/admin/realms/kc-features-demo
TOKEN_URL="$BASE/protocol/openid-connect/token"
RECEIVER_CLIENT=kc-ssf-receiver
RECEIVER_SECRET=kc-ssf-receiver-secret

json() { python3 -I -c "import json,sys;d=json.load(sys.stdin)
for k in sys.argv[1:]:
    d = d[k] if not k.isdigit() else d[int(k)]
print(d)" "$@"; }

receiver_token() {
  curl -s -X POST "$TOKEN_URL" -u "$RECEIVER_CLIENT:$RECEIVER_SECRET" \
    -d grant_type=client_credentials -d scope="ssf.manage ssf.read" | json access_token
}

echo "=== 0. One-time setup: assign ssf.read/ssf.manage optional scopes to kc-ssf-receiver ==="
ADMIN_TOKEN=$(curl -s -X POST http://localhost:8080/realms/master/protocol/openid-connect/token \
  -d grant_type=password -d client_id=admin-cli -d username=admin -d password=admin | json access_token)
CLIENT_UUID=$(curl -s "$ADMIN_BASE/clients?clientId=$RECEIVER_CLIENT" -H "Authorization: Bearer $ADMIN_TOKEN" | json 0 id)
for scope in ssf.manage ssf.read; do
  SCOPE_ID=$(curl -s "$ADMIN_BASE/client-scopes" -H "Authorization: Bearer $ADMIN_TOKEN" \
    | python3 -I -c "import json,sys;print([s['id'] for s in json.load(sys.stdin) if s['name']=='$scope'][0])")
  curl -s -o /dev/null -w "assign $scope -> HTTP %{http_code}\n" -X PUT \
    "$ADMIN_BASE/clients/$CLIENT_UUID/optional-client-scopes/$SCOPE_ID" -H "Authorization: Bearer $ADMIN_TOKEN"
done

echo
echo "=== 1. SSF discovery document ==="
curl -s "$BASE/.well-known/ssf-configuration" | python3 -I -m json.tool

echo
echo "=== 2. Register a POLL stream for the session-revoked CAEP event ==="
RTOKEN=$(receiver_token)
STREAM=$(curl -s -X POST "$BASE/ssf/transmitter/streams" \
  -H "Authorization: Bearer $RTOKEN" -H "Content-Type: application/json" \
  -d '{"delivery":{"method":"urn:ietf:rfc:8936"},"events_requested":["https://schemas.openid.net/secevent/caep/event-type/session-revoked"],"description":"Chapter 15 demo stream"}')
echo "$STREAM" | python3 -I -m json.tool
STREAM_ID=$(echo "$STREAM" | json stream_id)

echo
echo "=== 3. Log alice in and subscribe her as an SSF subject (default_subjects is NONE) ==="
OTP=$(node "$(dirname "$0")/../generate-otp.mjs" 2>/dev/null | tail -1 | awk '{print $1}')
ALICE_RESP=$(curl -s -X POST "$TOKEN_URL" -d grant_type=password -d client_id=kc-basics-client \
  -d username=alice -d password=alice-password -d totp="$OTP" -d scope=openid)
ALICE_SUB=$(echo "$ALICE_RESP" | python3 -I -c "
import json,sys,base64
# the access token carries no 'sub' claim on this build (it isn't a required
# claim per RFC 9068 unless the authorization server chooses to -- Keycloak's
# access token here omits it); the ID token always has one.
t = json.load(sys.stdin)['id_token']
p = t.split('.')[1]
p += '=' * (-len(p) % 4)
print(json.loads(base64.urlsafe_b64decode(p))['sub'])")
ALICE_REFRESH=$(echo "$ALICE_RESP" | json refresh_token)
echo "alice's sub: $ALICE_SUB"

RTOKEN=$(receiver_token)
curl -s -w "\nsubjects/add -> HTTP %{http_code}\n" -X POST "$BASE/ssf/transmitter/subjects/add" \
  -H "Authorization: Bearer $RTOKEN" -H "Content-Type: application/json" \
  -d '{"stream_id":"'"$STREAM_ID"'","subject":{"format":"iss_sub","iss":"'"$BASE"'","sub":"'"$ALICE_SUB"'"}}'

echo
echo "=== 4. Trigger the underlying action: log alice out ==="
curl -s -w "logout -> HTTP %{http_code}\n" -o /dev/null -X POST "$BASE/protocol/openid-connect/logout" \
  -d client_id=kc-basics-client -d refresh_token="$ALICE_REFRESH"

sleep 2
echo
echo "=== 5. Poll the stream: the dispatcher should have enqueued a signed SET ==="
RTOKEN=$(receiver_token)
POLL1=$(curl -s -X POST "$BASE/ssf/transmitter/receivers/$RECEIVER_CLIENT/streams/$STREAM_ID/poll" \
  -H "Authorization: Bearer $RTOKEN" -H "Content-Type: application/json" -d '{"maxEvents":5}')
echo "$POLL1" | python3 -I -m json.tool
SET_JTI=$(echo "$POLL1" | python3 -I -c "import json,sys;d=json.load(sys.stdin);print(next(iter(d['sets']),''))")
SET_JWT=$(echo "$POLL1" | python3 -I -c "import json,sys;d=json.load(sys.stdin);print(d['sets'].get('$SET_JTI',''))")

echo
echo "=== 6. Decode + cryptographically verify the SET's RS256 signature against the realm's JWKS ==="
node "$(dirname "$0")/verify-set.mjs" "$BASE/protocol/openid-connect/certs" "$SET_JWT"

echo
echo "=== 7. Ack the SET and poll again -- the queue should now be empty ==="
RTOKEN=$(receiver_token)
curl -s -X POST "$BASE/ssf/transmitter/receivers/$RECEIVER_CLIENT/streams/$STREAM_ID/poll" \
  -H "Authorization: Bearer $RTOKEN" -H "Content-Type: application/json" \
  -d '{"maxEvents":5,"ack":["'"$SET_JTI"'"]}' | python3 -I -m json.tool
