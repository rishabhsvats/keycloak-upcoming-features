# Chapter 10: Workflows (Identity Governance & Administration)

**Workflows** bring Identity Governance and Administration (IGA) capabilities to Keycloak: YAML-
or JSON-defined realm automations that run a chain of admin steps — `disable-user`, `delete-user`,
`notify-user`, `grant-role`, `join-group`, and more — against users or clients, triggered by an
event (`user-created`, `user-authenticated`, `user-role-granted(...)`, ...), gated by an optional
`if` condition, and spaced out over time with per-step `after` delays. It's the mechanism behind
joiner/mover/leaver (JML) automation: onboard a user with a role grant, nudge them a few times if
they go quiet, then disable or delete the account — all declared as data, not code. Workflows
shipped experimental in 26.4 and became fully supported in 26.6 (`Profile.Feature.WORKFLOWS`,
`Type.DEFAULT` — confirmed against `common/.../Profile.java` in this repo's pinned RHBK 26.6
source), so it runs unchanged on RHBK 26.6 with no feature flag needed.

This chapter builds **`contractor-auto-disable`**: a workflow that disables any newly-created user
tagged `account-type=contractor` a short grace period after creation, standing in for "a temporary
contractor account that auto-expires unless someone intervenes." It proves three things end to
end: the `if` condition actually gates which users get scheduled, a scheduled step really fires and
flips real state, and an admin can cancel a pending step before it fires (the "this contractor got
hired full-time, don't disable them" override).

## What's in the realm

**Nothing new is baked into the realm export.** Both the workflow definition and the demo users
are created live via the Admin REST API during the walkthrough — the same pattern Chapter 09 used
for its FGAP permission/policy, since that's genuinely how an admin would wire this up, and a
workflow with live-managed state (scheduled steps, execution history) doesn't round-trip cleanly
through static JSON import anyway.

One live, one-time **realm setup step** is required first (see Gotchas): this realm's declarative
User Profile only declares `username`/`email`/`firstName`/`lastName` by default, and silently drops
any other attribute sent on user creation — including the `account-type` attribute this chapter's
`if` condition depends on. The walkthrough's first step adds that attribute to the User Profile
config via `PUT .../users/profile`.

## Setup

```
podman-compose -f ../podman-compose.yml -f podman-compose.workflows.yml up -d
cd 10-workflows-iga
BASE=http://localhost:8080
```

(`podman-compose.workflows.yml` overrides the `command` to add
`--spi-events-listener--workflow-event-listener--step-runner-task-interval=10s`. Workflows' own
background task — the one that picks up due scheduled steps — only polls every **12 hours** by
default; without shortening it, this chapter's steps would be real but untestable within a
reasonable walkthrough. The server log confirms the override took effect:
`Workflow runner task scheduled: next execution at ..., then every PT10S`.)

```bash
ADMIN_TOKEN=$(curl -s -X POST "$BASE/realms/master/protocol/openid-connect/token" \
  -d client_id=admin-cli -d grant_type=password -d username=admin -d password=admin \
  | python3 -c "import sys,json; print(json.load(sys.stdin)['access_token'])")
```

## 1. Declare the `account-type` attribute on the User Profile

```bash
curl -s -H "Authorization: Bearer $ADMIN_TOKEN" "$BASE/admin/realms/kc-features-demo/users/profile" \
  > /tmp/profile.json
python3 -c "
import json
p = json.load(open('/tmp/profile.json'))
p['attributes'].append({
    'name': 'account-type',
    'displayName': 'Account type',
    'permissions': {'view': ['admin', 'user'], 'edit': ['admin']},
    'multivalued': False
})
json.dump(p, open('/tmp/profile_new.json', 'w'))
"
curl -s -o /dev/null -w "%{http_code}\n" -X PUT "$BASE/admin/realms/kc-features-demo/users/profile" \
  -H "Authorization: Bearer $ADMIN_TOKEN" -H "Content-Type: application/json" \
  --data-binary @/tmp/profile_new.json
# 200
```

Without this, `account-type` sent on user creation is accepted (`201`) but silently discarded —
`GET` the user back afterward and the `attributes` map isn't even present in the response.

## 2. Create the `contractor-auto-disable` workflow

```bash
cat > /tmp/workflow.yaml <<'EOF'
name: contractor-auto-disable
on: user-created
if: has-user-attribute(account-type=contractor)
steps:
  - uses: disable-user
    after: 15s
EOF

curl -s -i -X POST "$BASE/admin/realms/kc-features-demo/workflows" \
  -H "Authorization: Bearer $ADMIN_TOKEN" -H "Content-Type: application/yaml" \
  --data-binary @/tmp/workflow.yaml
```

```
HTTP/1.1 201 Created
Location: http://localhost:8080/admin/realms/kc-features-demo/workflows/06880951-ef7e-4e68-b081-f6df72bf189e
```

The Workflows API accepts both `Content-Type: application/yaml` and `application/json` on the same
endpoint — handy for keeping workflow definitions in Git and `curl`-ing them straight in from CI.
`after: 15s` is a 15-second stand-in for what would realistically be `after: 7d` or `after: 30d` in
production; the mechanism is identical either way.

## 3. Create three users: two contractors, one employee

```bash
curl -s -o /dev/null -w "%{http_code}\n" -X POST "$BASE/admin/realms/kc-features-demo/users" \
  -H "Authorization: Bearer $ADMIN_TOKEN" -H "Content-Type: application/json" \
  -d '{"username":"frank","enabled":true,"email":"frank@kc-features-demo.local","firstName":"Frank","lastName":"Contractor","attributes":{"account-type":["contractor"]}}'
# 201

curl -s -o /dev/null -w "%{http_code}\n" -X POST "$BASE/admin/realms/kc-features-demo/users" \
  -H "Authorization: Bearer $ADMIN_TOKEN" -H "Content-Type: application/json" \
  -d '{"username":"grace","enabled":true,"email":"grace@kc-features-demo.local","firstName":"Grace","lastName":"Employee","attributes":{"account-type":["employee"]}}'
# 201

curl -s -o /dev/null -w "%{http_code}\n" -X POST "$BASE/admin/realms/kc-features-demo/users" \
  -H "Authorization: Bearer $ADMIN_TOKEN" -H "Content-Type: application/json" \
  -d '{"username":"henry","enabled":true,"email":"henry@kc-features-demo.local","firstName":"Henry","lastName":"Promoted","attributes":{"account-type":["contractor"]}}'
# 201
```

```bash
FRANK_ID=$(curl -s -H "Authorization: Bearer $ADMIN_TOKEN" "$BASE/admin/realms/kc-features-demo/users?username=frank" | python3 -c "import sys,json;print(json.load(sys.stdin)[0]['id'])")
GRACE_ID=$(curl -s -H "Authorization: Bearer $ADMIN_TOKEN" "$BASE/admin/realms/kc-features-demo/users?username=grace" | python3 -c "import sys,json;print(json.load(sys.stdin)[0]['id'])")
HENRY_ID=$(curl -s -H "Authorization: Bearer $ADMIN_TOKEN" "$BASE/admin/realms/kc-features-demo/users?username=henry" | python3 -c "import sys,json;print(json.load(sys.stdin)[0]['id'])")
```

## 4. Check what got scheduled

Each `POST /users` fires a Keycloak **admin event** (`CREATE` on resource type `USER`), which the
`user-created` workflow trigger listens for globally, regardless of the realm's `eventsListeners`
list — Workflows registers as an `isGlobal()` event listener, so it's always wired in once the
feature is enabled. The `if` condition then decides whether a step actually gets scheduled:

```bash
curl -s -H "Authorization: Bearer $ADMIN_TOKEN" "$BASE/admin/realms/kc-features-demo/workflows/scheduled/$FRANK_ID"
```
```json
[{"id":"06880951-ef7e-4e68-b081-f6df72bf189e","name":"contractor-auto-disable","on":"user-created","if":"has-user-attribute(account-type=contractor)","steps":[{"uses":"disable-user","after":"15s","scheduled-at":1798100962964,"status":"PENDING","id":"7ae751f1-9ff9-408d-b97d-48103beb0cb7"}]}]
```

```bash
curl -s -H "Authorization: Bearer $ADMIN_TOKEN" "$BASE/admin/realms/kc-features-demo/workflows/scheduled/$GRACE_ID"
```
```json
[]
```

`grace` (`account-type=employee`) never matched the `if` condition, so **no step was ever scheduled
for her** — the condition is evaluated once, at trigger time, not retroactively.

```bash
curl -s -H "Authorization: Bearer $ADMIN_TOKEN" "$BASE/admin/realms/kc-features-demo/workflows/scheduled/$HENRY_ID"
```
```json
[{"id":"06880951-ef7e-4e68-b081-f6df72bf189e", ... "status":"PENDING", ...}]
```

`henry` matched too (also a contractor) and has the same pending step.

## 5. Cancel a pending step: `henry` gets hired full-time

An admin can deactivate a workflow for a specific resource before its scheduled step fires —
the "promoted to full-time, don't disable them" override:

```bash
WID=$(curl -s -H "Authorization: Bearer $ADMIN_TOKEN" -H "Accept: application/json" \
  "$BASE/admin/realms/kc-features-demo/workflows" | python3 -c "import sys,json;print(json.load(sys.stdin)[0]['id'])")

curl -s -o /dev/null -w "%{http_code}\n" -X POST \
  "$BASE/admin/realms/kc-features-demo/workflows/$WID/deactivate/USERS/$HENRY_ID" \
  -H "Authorization: Bearer $ADMIN_TOKEN" -H "Content-Type: application/json"
# 204

curl -s -H "Authorization: Bearer $ADMIN_TOKEN" "$BASE/admin/realms/kc-features-demo/workflows/scheduled/$HENRY_ID"
# []
```

The pending step is gone. `henry` keeps his account, with no manual "undo the disable" step needed
later, since it never ran. (The counterpart `POST .../activate/{type}/{resourceId}?notBefore=...`
endpoint can also kick off a workflow manually for a resource outside its normal trigger — e.g. to
fire it immediately with `notBefore=0`, or re-arm it at a specific ISO-8601 time — not exercised
here since `user-created` already covers this chapter's trigger.)

## 6. Wait for the step-runner tick, then check final state

The background step-runner task (now polling every 10s, per the compose override) picks up
`frank`'s step once its `after: 15s` delay has elapsed:

```bash
sleep 35
for u in frank grace henry; do
  ID=$(curl -s -H "Authorization: Bearer $ADMIN_TOKEN" "$BASE/admin/realms/kc-features-demo/users?username=$u" | python3 -c "import sys,json;print(json.load(sys.stdin)[0]['id'])")
  ENABLED=$(curl -s -H "Authorization: Bearer $ADMIN_TOKEN" "$BASE/admin/realms/kc-features-demo/users/$ID" | python3 -c "import sys,json;print(json.load(sys.stdin)['enabled'])")
  echo "$u enabled=$ENABLED"
done
```

```
frank enabled=False
grace enabled=True
henry enabled=True
```

Exactly the three outcomes the workflow was designed to produce: `frank` (matched, timer ran to
completion) is disabled; `grace` (never matched the condition) was untouched; `henry` (matched, but
deactivated before the timer fired) kept his account.

## Gotchas

- **Declarative User Profile silently drops unknown attributes.** `kc-features-demo`'s User
  Profile declares only `username`/`email`/`firstName`/`lastName` by default
  (`unmanagedAttributePolicy` is unset/disabled). Sending `attributes: {"account-type": [...]}` on
  user creation returns `201` with no error, but the attribute is gone — not even an empty
  `attributes` map shows up on `GET`. The `if: has-user-attribute(...)` condition then silently
  never matches anyone. This chapter's step 1 (`PUT .../users/profile` adding the attribute
  declaration) is required before the workflow can ever schedule a step for a user tagged this way.
- **The step-runner poll interval, not the step's own `after` delay, is usually the real wait.**
  Keycloak's own blog is explicit that shortening `after` values alone "isn't enough" — the
  background task that picks up due steps only checks every 12 hours by default
  (`spi-events-listener--workflow-event-listener--step-runner-task-interval`, confirmed in
  `WorkflowsEventListenerFactory.java`). A step due in 30 seconds can sit parked for most of a day
  in an unconfigured deployment; this is worth calling out for anyone configuring Workflows for
  real, not just for this chapter's demo-speed tuning.
- **`on: user-created` fires from admin-created users too, not just self-registration.** The
  underlying `UserCreatedWorkflowEventProvider` matches either a `REGISTER` login event *or* an
  admin `CREATE` event on resource type `USER` — so `POST /admin/realms/.../users` (what this
  chapter and most provisioning tooling actually calls) triggers it, with no separate "admin
  workflow" vs. "self-service workflow" distinction needed.
- **`GET .../workflows` and `GET .../workflows/{id}` default to YAML, not JSON.** Both endpoints
  `@Produces` either YAML or JSON; with curl's default `Accept: */*` and no explicit
  `Accept: application/json`, the server picks YAML (confirmed: `Content-Type:
  application/yaml;charset=UTF-8` in the response), which `python3 -m json.tool` then fails to
  parse. `GET .../workflows/scheduled/{resourceId}` is JSON-only and unaffected.
