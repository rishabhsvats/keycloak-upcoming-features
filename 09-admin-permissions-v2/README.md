# Chapter 09: Fine-Grained Admin Permissions V2

**Fine-Grained Admin Permissions V2** (FGAP V2) lets a realm hand out *narrow* admin rights —
"manage members of this one group", "view this one client" — instead of the old all-or-nothing
choice between a built-in `realm-management` role (which applies realm-wide) and Keycloak 1.x's
original Fine-Grained Admin Permissions (now deprecated). V2 reuses Keycloak's own authorization
services engine (the same resources/scopes/policies/permissions model from UMA-protected APIs)
but points it at four fixed, built-in **resource types** — `Users`, `Groups`, `Clients`, `Roles` —
instead of application-defined ones. It's GA and enabled by default since 26.2 (`Type.DEFAULT` in
`Profile.Feature.ADMIN_FINE_GRAINED_AUTHZ_V2`, confirmed against this repo's pinned RHBK 26.6
source); only a **realm itself** has to opt in, per realm.

This chapter creates `fin-admin`, an admin scoped to exactly one group (`finance`), and proves via
the Admin REST API that `fin-admin` can view and list that group and its members, but gets a clean
403 the moment they touch the `ops` group or try an action (adding a member) their permission
doesn't cover — without ever touching a `realm-management` role scoped to the whole realm.

## What's in the realm

- **`"adminPermissionsEnabled": true`** — a new top-level realm attribute (not nested under
  `attributes`, like Chapter 08's `clientPolicies`). Setting it **in the realm export JSON itself**
  is enough: `RealmManager.importRealm` checks this flag during import and auto-creates a
  **`admin-permissions` client** with its own authorization resource server, pre-loaded with the
  four fixed resource types and their scopes (`Groups` gets `view`, `manage`, `view-members`,
  `manage-members`, `manage-membership`, `manage-membership-of-members`, `impersonate-members`,
  etc.) — confirmed by reading `AdminPermissionsSchema.init()` and its caller in `RealmManager`,
  and by inspecting the realm after import (`GET /admin/realms/kc-features-demo/clients?clientId=admin-permissions`
  returns a real client with `authorizationServicesEnabled: true`, with zero manual client
  definition needed in this repo's realm export).
- **Two new groups**, `/finance` and `/ops`, plus three new users: **`dave`** (member of
  `/finance`), **`erin`** (member of `/ops`), and **`fin-admin`**, the scoped admin — a plain user
  with the realm's ordinary `kc-user` role and **nothing else baked into the export**. The two
  `realm-management` client roles `fin-admin` needs (`query-users`, `query-groups` — see Gotchas)
  are granted directly on the user in the export, same shape as the other chapters' per-chapter
  client roles.
- **No FGAP policy/permission is baked into the realm export** — the walkthrough below creates
  them live via the Admin REST authorization-services API on the `admin-permissions` client,
  exactly as an admin would when scoping a new hire's access. That's the actual feature; the realm
  export only sets the stage (the flag, the groups, the users).

## Setup

```
podman-compose up -d
cd 09-admin-permissions-v2
BASE=http://localhost:8080
```

Get a master-realm super-admin token — the only identity in this chapter that still uses the
classic cross-realm admin shortcut, used purely to wire up `fin-admin`'s scoped permission (a real
deployment would do this same wiring from an admin console, as `fin-admin`'s own creator):

```bash
ADMIN_TOKEN=$(curl -s -X POST "$BASE/realms/master/protocol/openid-connect/token" \
  -d client_id=admin-cli -d grant_type=password -d username=admin -d password=admin \
  | python3 -c "import sys,json; print(json.load(sys.stdin)['access_token'])")
```

## 1. Find the auto-created `admin-permissions` client, the two groups, and `fin-admin`'s user id

```bash
AP_CLIENT_ID=$(curl -s -H "Authorization: Bearer $ADMIN_TOKEN" \
  "$BASE/admin/realms/kc-features-demo/clients?clientId=admin-permissions" \
  | python3 -c "import sys,json; print(json.load(sys.stdin)[0]['id'])")
FINANCE_GROUP_ID=$(curl -s -H "Authorization: Bearer $ADMIN_TOKEN" \
  "$BASE/admin/realms/kc-features-demo/groups?search=finance" \
  | python3 -c "import sys,json; print(json.load(sys.stdin)[0]['id'])")
OPS_GROUP_ID=$(curl -s -H "Authorization: Bearer $ADMIN_TOKEN" \
  "$BASE/admin/realms/kc-features-demo/groups?search=ops" \
  | python3 -c "import sys,json; print(json.load(sys.stdin)[0]['id'])")
FIN_ADMIN_ID=$(curl -s -H "Authorization: Bearer $ADMIN_TOKEN" \
  "$BASE/admin/realms/kc-features-demo/users?username=fin-admin" \
  | python3 -c "import sys,json; print(json.load(sys.stdin)[0]['id'])")

echo "admin-permissions client: $AP_CLIENT_ID"
echo "finance group: $FINANCE_GROUP_ID / ops group: $OPS_GROUP_ID"
echo "fin-admin user: $FIN_ADMIN_ID"
```

Nothing here is FGAP-specific — these are the same `GET` calls any admin script would use to
resolve names to ids before configuring anything.

## 2. Create a user policy matching only `fin-admin`

FGAP permissions are evaluated the same way as any other Keycloak authorization policy: a
**permission** ties resource(s) + scope(s) to one or more **policies** that decide *who* it applies
to. Here that's the simplest kind, a user policy naming exactly one user:

```bash
curl -s -X POST "$BASE/admin/realms/kc-features-demo/clients/$AP_CLIENT_ID/authz/resource-server/policy/user" \
  -H "Authorization: Bearer $ADMIN_TOKEN" -H "Content-Type: application/json" \
  -d "{\"name\":\"Only fin-admin\",\"logic\":\"POSITIVE\",\"users\":[\"$FIN_ADMIN_ID\"]}"

POLICY_ID=$(curl -s -H "Authorization: Bearer $ADMIN_TOKEN" \
  "$BASE/admin/realms/kc-features-demo/clients/$AP_CLIENT_ID/authz/resource-server/policy?name=Only%20fin-admin" \
  | python3 -c "import sys,json; print(json.load(sys.stdin)[0]['id'])")
echo "POLICY_ID=$POLICY_ID"
```

A real deployment would more likely use a **group** or **role** policy here (e.g. "anyone in
`/finance-team-leads`") so scoping a new hire is just a group-membership change — a user policy is
the simplest one to demonstrate with a single admin.

## 3. Create the scope permission: view the `finance` group and its members, nothing else

```bash
curl -s -X POST "$BASE/admin/realms/kc-features-demo/clients/$AP_CLIENT_ID/authz/resource-server/permission/scope" \
  -H "Authorization: Bearer $ADMIN_TOKEN" -H "Content-Type: application/json" \
  -d "{\"name\":\"View finance group\",\"resourceType\":\"Groups\",\"resources\":[\"$FINANCE_GROUP_ID\"],\"scopes\":[\"view\",\"view-members\"],\"policies\":[\"$POLICY_ID\"]}" \
  | python3 -m json.tool
```

**Expected result**: a `ScopePermissionRepresentation` with `resourceType: "Groups"`. Note that
`resources` names the **group's own id**, not a pre-created "resource" object — FGAP auto-resolves
(and auto-creates, on first reference) a resource for that id under the hood
(`AdminPermissionsSchema.getOrCreateResource`), so there's no separate resource-creation step.
`manage-members`/`manage`/`manage-membership` are deliberately left out — `fin-admin` can look, not
touch, which step 6 below exercises.

## 4. Log in as `fin-admin` and list groups — the list itself is scoped

```bash
FIN_TOKEN=$(curl -s -X POST "$BASE/realms/kc-features-demo/protocol/openid-connect/token" \
  -d client_id=admin-cli -d grant_type=password -d username=fin-admin -d password=fin-admin-password \
  | python3 -c "import sys,json; print(json.load(sys.stdin)['access_token'])")

curl -s -w "\nHTTP %{http_code}\n" -H "Authorization: Bearer $FIN_TOKEN" \
  "$BASE/admin/realms/kc-features-demo/groups"
```

**Expected result**: `HTTP 200` with a **single** group in the array — `finance` — even though
`ops` also exists in the realm. FGAP V2 doesn't just gate individual endpoints; it filters list
results down to what the caller's permissions actually cover, the same way a real "my groups"
admin screen would behave for a scoped admin.

**Note on the client**: this (and every call below) uses **`admin-cli`**, not this repo's usual
`kc-basics-client`. `admin-cli`'s default client scopes include a dedicated **`kc-admin-api`**
client scope that `kc-basics-client` doesn't carry — without it, *every* call to
`/admin/realms/...` returns a bare `401 Unauthorized` with no server-side event logged at all,
regardless of what roles or FGAP permissions the user actually has. This one tripped up drafting
this chapter: a `realm-admin` role grant and a correctly-configured FGAP permission both looked
like they were being silently ignored, when the real cause was the token itself never being
accepted as an admin-API token in the first place.

## 5. View the `finance` group and its members directly

```bash
echo "=== GET finance group ==="
curl -s -w "\nHTTP %{http_code}\n" -H "Authorization: Bearer $FIN_TOKEN" \
  "$BASE/admin/realms/kc-features-demo/groups/$FINANCE_GROUP_ID"

echo "=== GET finance group members ==="
curl -s -w "\nHTTP %{http_code}\n" -H "Authorization: Bearer $FIN_TOKEN" \
  "$BASE/admin/realms/kc-features-demo/groups/$FINANCE_GROUP_ID/members"
```

**Expected result**: both `HTTP 200`; the members call returns exactly one user, `dave`. The
group representation's own `"access"` object reports `"view": true, "viewMembers": true,
"manageMembers": false, "manage": false, "manageMembership": false` — a direct readout of exactly
the two scopes step 3 granted and no others.

## 6. Rejected: the `ops` group is out of scope entirely

```bash
echo "=== GET ops group directly ==="
curl -s -w "\nHTTP %{http_code}\n" -H "Authorization: Bearer $FIN_TOKEN" \
  "$BASE/admin/realms/kc-features-demo/groups/$OPS_GROUP_ID"

echo "=== GET ops group members ==="
curl -s -w "\nHTTP %{http_code}\n" -H "Authorization: Bearer $FIN_TOKEN" \
  "$BASE/admin/realms/kc-features-demo/groups/$OPS_GROUP_ID/members"
```

**Expected result**: both `HTTP 403 Forbidden`. `fin-admin` holds the realm-management
`query-groups`/`query-users` roles needed to call these endpoints *at all* (see Gotchas), but no
FGAP permission mentions the `ops` group, so `FineGrainedAdminPermissionEvaluator` denies both.

## 7. Rejected: even inside `finance`, an ungranted scope is still denied

```bash
ERIN_ID=$(curl -s -H "Authorization: Bearer $ADMIN_TOKEN" \
  "$BASE/admin/realms/kc-features-demo/users?username=erin" \
  | python3 -c "import sys,json; print(json.load(sys.stdin)[0]['id'])")

curl -s -w "\nHTTP %{http_code}\n" -X PUT -H "Authorization: Bearer $FIN_TOKEN" \
  "$BASE/admin/realms/kc-features-demo/users/$ERIN_ID/groups/$FINANCE_GROUP_ID"
```

**Expected result**: `HTTP 403 Forbidden`. This targets the *in-scope* `finance` group, but adding
a member needs the `manage-members` scope, which step 3 never granted `fin-admin` — proof that FGAP
V2's scoping is per-action, not just per-resource: naming a resource in a permission only unlocks
the scopes that permission actually lists.

## Cleanup

```
podman-compose down
```

## Gotchas

- **Admin REST access needs `kc-admin-api` on the token, independent of FGAP or roles entirely.**
  `admin-cli`'s built-in default client scopes include it; this repo's own `kc-basics-client`
  doesn't. Every `/admin/realms/...` call in this chapter uses `admin-cli` for that reason — using
  `kc-basics-client` here produces a flat, unlogged `401` no matter what the user's roles or FGAP
  permissions actually allow.
- **`fin-admin` still needs the plain `query-groups`/`query-users` realm-management client roles**
  to reach the group/user endpoints at all — confirmed by reading `GroupPermissionsV2` in
  Keycloak's own source (`services/.../fgap/GroupPermissionsV2.java`): `canView`/`canViewMembers`
  first check `root.hasOneAdminRole(VIEW_USERS, MANAGE_USERS)` and only fall back to the FGAP
  evaluator if that's absent. FGAP V2 *narrows* what a realm-management role would otherwise grant
  broadly; it doesn't replace the need for the realm-management role that gates the endpoint
  category in the first place. Granting `fin-admin` `MANAGE_USERS` or `VIEW_USERS` directly
  (instead of the narrower `query-*` roles) would have made every FGAP permission in this chapter a
  no-op, since those broader roles already return `true` before FGAP is even consulted.
  `AdminPermissionsSchema.isSupportedPolicyType`/`getPolicyEvaluator` show the same
  "FGAP only activates for the `admin-permissions` client's own resource server" pattern elsewhere.
- **A permission's `resources` field names the *target entity's own id*** (a group id here;
  a client's internal id or a role's id for the other resource types), not some separately-created
  resource object — `AdminPermissionsSchema.getOrCreateResource` resolves and lazily creates the
  underlying authorization-services `Resource` the first time a permission references that id.
- **`adminPermissionsEnabled` is a top-level `RealmRepresentation` field**, not nested under
  `attributes` — the same "read the model class, don't guess" lesson as Chapter 08's
  `clientPolicies`, confirmed in `RealmRepresentation.java` and exercised by setting it directly in
  this chapter's realm export.
