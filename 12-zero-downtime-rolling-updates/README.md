# Chapter 12: Zero-downtime rolling updates

Upgrading a clustered Keycloak deployment used to mean a visible gap: take a node down, its
in-flight logins and token refreshes fail, and anyone mid-session feels it. **Zero-downtime patch
releases** (promoted from preview to **supported and enabled by default in 26.6**) let you roll a
patch-version upgrade across a cluster's nodes one at a time, with no node ever handed traffic it
can't serve correctly. Two mechanisms do the work:

- **Persistent user sessions** (GA, enabled by default since Keycloak 26): online user and client
  sessions are written to the database, not just kept in each node's in-memory Infinispan cache. A
  session a user started on one node is still readable from the database if that node restarts or
  a *different* node later needs it — the precondition for a restart not to look like a logout.
- **Graceful HTTP shutdown** (new in 26.6, `--shutdown-delay` / `--shutdown-timeout`, one-second
  defaults): on a termination signal, a node spends a pre-shutdown window reporting not-ready
  (so a Kubernetes-style readiness-gated load balancer stops sending it new requests) while
  draining the HTTP/1.1 and HTTP/2 connections it already has, before actually exiting.

This chapter proves the **single-host rolling-restart mechanics these two mechanisms rely on** on
the local `podman-compose` track — two Keycloak nodes sharing one Postgres database, a restart of
one node while a client keeps polling the other, and a session created before the restart still
valid after it. It does **not** attempt a full multi-site/multi-cluster HA demo (chapter 14's
runbook is the one chapter reserved for the Operator/OpenShift track) or a real load balancer with
readiness-probe-based draining — Keycloak's own `update-compatibility` tooling and the Operator's
`Auto` update strategy are the pieces that turn these mechanics into an actual production rollout,
and are described rather than built here.

## What's new in this chapter

Unlike every other chapter so far, this one needs an **external database shared by two Keycloak
nodes** — the base stack's default dev-mode storage is a private, per-container H2 database, which
two separate containers can't share. `podman-compose.ha.yml` adds:

- **`postgres`**: a plain Postgres 16 container, `keycloak`/`keycloak`/`keycloak` as DB/user/password.
- **`keycloak`** (this chapter's "node A"): the base stack's node, re-pointed at `postgres` via
  `KC_DB`/`KC_DB_URL`/`KC_DB_USERNAME`/`KC_DB_PASSWORD`, and given `--shutdown-delay=1s
  --shutdown-timeout=5s` so its shutdown is the graceful kind this feature relies on, not an
  instant kill.
- **`keycloak-b`** ("node B"): a second node, same image/DB config, published on `8081` instead of
  `8080`, **without** `--import-realm` — it joins the same already-imported realm in the shared
  database rather than racing node A to create it.

Neither node is configured to cluster with the other (no shared Infinispan/JGroups stack) — that's
deliberate. What the demo below shows is that the **database alone**, via persistent user
sessions, is enough to survive a node restart; Infinispan clustering is a separate, orthogonal
concern this chapter doesn't need to stand up.

## Setup

Bring up Postgres and node A first, and wait for node A to report ready, **before** starting node
B — both nodes starting at once race each other to import the realm into the same empty database.

```bash
cd 12-zero-downtime-rolling-updates
podman-compose -f ../podman-compose.yml -f podman-compose.ha.yml up -d postgres keycloak

# wait until this returns 200
until curl -s -o /dev/null -w '%{http_code}' http://localhost:8080/realms/kc-features-demo | grep -q 200; do sleep 3; done

podman-compose -f ../podman-compose.yml -f podman-compose.ha.yml up -d keycloak-b

# wait until this returns 200 too
until curl -s -o /dev/null -w '%{http_code}' http://localhost:8081/realms/kc-features-demo | grep -q 200; do sleep 3; done

BASE_A=http://localhost:8080
BASE_B=http://localhost:8081
```

Node A's log shows a real import (`Realm 'kc-features-demo' imported`); node B's shows
`Realm 'kc-features-demo' already exists. Import skipped` — proof both nodes are reading the same
Postgres database, not two independent realms.

## 1. Log in via node A, keep the refresh token

```bash
TOKEN_RESP=$(curl -s -X POST "$BASE_A/realms/kc-features-demo/protocol/openid-connect/token" \
  -d grant_type=password -d client_id=kc-basics-client \
  -d username=bob -d password=bob-password -d scope=openid)
REFRESH_TOKEN=$(echo "$TOKEN_RESP" | python3 -c "import sys,json; print(json.load(sys.stdin)['refresh_token'])")
```

`bob` (not `alice`) avoids Chapter 01's OTP-conditional step in Direct Grant, same choice Chapter
04 made.

## 2. Poll node B in the background while restarting node A

```bash
( for i in $(seq 1 24); do
    code=$(curl -s -o /dev/null -w "%{http_code}" --max-time 5 "$BASE_B/realms/kc-features-demo")
    echo "poll $i -> $code"
    sleep 0.5
  done ) > poll-node-b.log &
POLL_PID=$!

sleep 1
podman stop keycloak-upcoming-features_keycloak_1   # node A - graceful, honors --shutdown-delay/--shutdown-timeout

wait $POLL_PID
grep -vc " 200$" poll-node-b.log   # expect 0
```

**Expected result**: `0` — every one of node B's 24 polls (spanning well past node A's full
`podman stop`) returns `200`. Node B never depended on node A for anything; the point being proved
here is simply "the surviving node keeps answering while the other one restarts," the half of
zero-downtime a load balancer with readiness-aware routing turns into "clients never notice."

## 3. Bring node A back and refresh the pre-restart session through it

```bash
podman-compose -f ../podman-compose.yml -f podman-compose.ha.yml up -d keycloak
until curl -s -o /dev/null -w '%{http_code}' "$BASE_A/realms/kc-features-demo" | grep -q 200; do sleep 3; done

curl -s -X POST "$BASE_A/realms/kc-features-demo/protocol/openid-connect/token" \
  -d grant_type=refresh_token -d client_id=kc-basics-client -d refresh_token="$REFRESH_TOKEN" \
  | python3 -m json.tool
```

**Expected result**: a `200` with a fresh `access_token`/`refresh_token` pair — the refresh token
from step 1, issued *before* node A was stopped, is still valid *after* node A fully exited and
restarted as a brand-new process. Nothing kept it alive in memory; it survived because
**persistent user sessions** wrote it to Postgres, and the restarted node read it back from there.
This is the mechanic that makes a rolling restart safe for a user mid-session, demonstrated without
needing a second node at all.

## 4. Check rolling-update compatibility with `update-compatibility`

Before a real cluster rolls a patch upgrade, `kc.sh update-compatibility` answers "is this
specific config change safe to roll, or does it need a full recreate?" — run once against the
*old* config to capture metadata, then against the *new* config to check it.

```bash
podman exec keycloak-upcoming-features_keycloak_1 \
  /opt/keycloak/bin/kc.sh update-compatibility metadata \
  --db postgres --db-url jdbc:postgresql://postgres:5432/keycloak \
  --db-username keycloak --db-password keycloak \
  --file=/tmp/metadata.json

podman exec keycloak-upcoming-features_keycloak_1 \
  /opt/keycloak/bin/kc.sh update-compatibility check \
  --db postgres --db-url jdbc:postgresql://postgres:5432/keycloak \
  --db-username keycloak --db-password keycloak \
  --file=/tmp/metadata.json
echo "exit: $?"
```

**Expected result**: `[OK] Rolling Update is available.`, exit code `0` — checking the exact same
config against its own metadata is trivially compatible.

Now check a config change that touches the cache layer, one of the option groups the docs call out
as always forcing a recreate (alongside most `--db-*` options):

```bash
podman exec keycloak-upcoming-features_keycloak_1 \
  /opt/keycloak/bin/kc.sh update-compatibility check \
  --db postgres --db-url jdbc:postgresql://postgres:5432/keycloak \
  --db-username keycloak --db-password keycloak \
  --cache local \
  --file=/tmp/metadata.json
echo "exit: $?"
```

**Expected result**: `[cacheEmbedded] Rolling Update is not available. 'cacheEmbedded.configFile'
is incompatible: ... -> not_found.`, exit code **3** ("Rolling Update not possible — requires full
shutdown before applying the new config"). A patch-version bump with no such option changes exits
`0`; changing a `--cache*`/most `--db-*` option, or disabling the `rolling-updates` feature
itself (exit `4`), means plan for a full shutdown instead of a rolling one. Tooling output, not
this chapter's own judgment call, is the documented way to know which case you're in.

## Cleanup

```bash
podman-compose -f ../podman-compose.yml -f podman-compose.ha.yml down
```

## Gotchas

1. **Two nodes sharing a database still don't share a login session end-to-end** unless they also
   share a hostname. Node A and node B each derive their token issuer (`iss`) from whatever
   hostname/port the client happened to call them on (`http://localhost:8080/realms/...` vs.
   `http://localhost:8081/realms/...` here), so a token issued by node A is flatly rejected
   (`Invalid token issuer`) if presented to node B directly. This isn't a bug this chapter works
   around — it's *why* a real rollout puts every node behind one externally-visible hostname (a
   Route/Ingress/LB), so the issuer a client sees never depends on which backend pod answered.
   This chapter sidesteps it on purpose: step 3 re-uses node A's own session specifically to keep
   the proof to "the database persisted this, independent of any LB," without needing to also
   build and tune a reverse proxy.
2. **A naive round-robin reverse proxy in front of both nodes does *not* give you zero downtime for
   free.** An earlier draft of this chapter put a plain nginx proxy in front of both nodes and hit
   this directly: nginx's passive health checks only mark a backend down *after* a request to it
   has already failed, and with default timeouts that failure can take tens of seconds to surface,
   during which requests routed to the stopping node hang rather than failing over. The real
   zero-downtime story in production relies on a readiness-probe-aware load balancer (a Kubernetes
   `Service`/Route watching the pod's readiness endpoint) pulling a draining node out of rotation
   the moment `--shutdown-delay` flips it to not-ready — not a proxy discovering the failure after
   the fact. That's infrastructure the Keycloak Operator's `Auto` update strategy assumes and
   orchestrates; this chapter demonstrates the node-local mechanics it depends on, not a
   homemade substitute for it.
3. **`update-compatibility check`'s exit code is the contract, not its text output.** The docs
   explicitly warn that the metadata file's internal structure may change between releases — only
   exit codes `0`/`3`/`4` (plus `1`/`2` for tooling errors) are meant to be relied on by scripts.
4. **Every option set at `start` time must also be passed to both `update-compatibility` commands**
   — `metadata` and `check` don't read `podman-compose.yml`/environment variables the running
   server used; they need the same `--db*` flags spelled out explicitly, or the comparison is
   meaningless.
5. **Scope note**: this project's base stack runs every other chapter in Keycloak's own `start-dev`
   mode, which already disables hostname/TLS strictness — real zero-downtime rolling updates are a
   `start` (production mode) concern, since that's where the Operator and update-compatibility
   tooling actually operate. `start-dev` still accepts the same `KC_DB*`/`--shutdown-*`/
   `update-compatibility` options unchanged, so this chapter uses it only to stay consistent with
   the rest of the project's local setup, not because it's where a real deployment would run this.
