# Chapter 14: Multi-cluster v2 / stateless mode runbook

**Multi-cluster v2** (the `stateless` feature) is Keycloak's current architecture for running one
logical Keycloak deployment across two independent clusters — in this chapter's case, two
OpenShift clusters. It replaces the older, now-**deprecated** multi-site v1 architecture, which
needed an external, cross-site-replicated Infinispan cluster plus its own fencing automation. V2
drops all of that: sessions, action tokens, and login-failure counters move into the **shared
database** instead, and cross-cluster cache invalidation rides a database-backed outbox rather than
Infinispan cross-site replication. The feature went preview in Keycloak 26.7 and was **promoted to
supported (still disabled-by-default) in 26.8.0**.

This chapter is the **one exception** to every other chapter in this repo: it is a **runbook**, not
a live walkthrough. No second OpenShift cluster is available to this project, so nothing here has
been executed end-to-end — every step, manifest, and verification command below is ready to run
once two clusters and a shared database exist, sourced from Keycloak's own Operator v2 deployment
guide and concepts docs (see [Sources](#sources); full research trail in
[`wayfinder/research/14-findings.md`](../wayfinder/research/14-findings.md)).

## Traffic model: active-active, not active-passive

**This is active-active for request-serving traffic.** Both clusters serve live login/token
traffic concurrently behind a global load balancer — there is no primary/standby split for
requests. The one place an active/passive distinction *does* apply is **background jobs**
(scheduled tasks): these run on a single active cluster at a time and are automatically
redistributed to the other cluster if that cluster fails. Keep those two facts separate when
reading or writing about this deployment mode — conflating them (asserting the whole deployment is
"active-passive") is a common and incorrect simplification; see
[`wayfinder/research/14-findings.md`](../wayfinder/research/14-findings.md#7-active-active-vs-active-passive--important-contradicts-the-tickets-premise)
for the sourcing, including an explicit maintainer statement on this point.

## Architecture at a glance

- **Two OpenShift clusters**, each running its own RHBK Operator and its own set of Keycloak pods
  (`spec.instances`), fronted by its own internal load balancer.
- **One shared, synchronously-replicated database** reachable from both clusters — not two
  separate databases. The reference topology is a single DB cluster with a primary in one
  availability zone and a synchronously-replicated reader in the other (e.g. "two OpenShift
  single-AZ clusters in the same AWS region" in Keycloak's own reference architecture).
- **No external/cross-site Infinispan.** Each Keycloak pod keeps only a local, in-process
  (embedded) cache for its own cluster; invalidation *between* the two clusters goes through the
  shared database, not a cache protocol.
- **One external/global load balancer** in front of both clusters' internal load balancers,
  routing live traffic to both sites and health-checking at the site level.
- **Identical public hostname** across both clusters — `keycloak.example.com` must resolve to the
  global LB and present the same certificate (or a certificate sharing a SAN) no matter which site
  answers.

```
                         ┌─────────────────────┐
                         │   Global/external    │
                         │   load balancer       │
                         │ (keycloak.example.com)│
                         └──────────┬───────────┘
                    ┌───────────────┴────────────────┐
                    │                                 │
          ┌─────────▼─────────┐             ┌─────────▼─────────┐
          │   OpenShift        │             │   OpenShift        │
          │   Cluster A         │             │   Cluster B         │
          │  (CLUSTER_A)         │             │  (CLUSTER_B)         │
          │  RHBK Operator       │             │  RHBK Operator       │
          │  Keycloak pods ×2    │             │  Keycloak pods ×2    │
          │  (embedded cache     │             │  (embedded cache     │
          │   only, no cross-    │             │   only, no cross-    │
          │   site Infinispan)   │             │   site Infinispan)   │
          └─────────┬─────────┘             └─────────┬─────────┘
                    │                                 │
                    └───────────────┬─────────────────┘
                                     │
                       ┌─────────────▼─────────────┐
                       │  One shared, synchronously  │
                       │  replicated database         │
                       │  (primary in AZ-A, sync       │
                       │   reader in AZ-B)             │
                       └───────────────────────────────┘
```

## Prerequisites

Confirm every one of these before starting — they're hard requirements from Keycloak's own docs,
not suggestions:

- **Two OpenShift clusters**, cluster-admin access to both, OLM available on both (standard on
  OpenShift).
- **One shared database** reachable from both clusters, with **synchronous replication** between
  its sites. Keycloak does not manage this replication itself — "must be validated with the
  database vendor." PostgreSQL is the vendor used in Keycloak's own worked example; this runbook
  assumes Postgres.
- **Round-trip and commit latency between the two clusters/sites under 10ms** (under 5ms
  suggested). This is the single most important network constraint — it's what makes synchronous
  DB replication and cross-cluster cache invalidation viable at all. If your two sites don't meet
  this, stop here: this architecture isn't a fit, regardless of how the rest of the setup goes.
- **Clock skew under 10 seconds** across all nodes in both clusters (NTP/chrony on both
  OpenShift clusters is normally enough) — a skew above this can cause cache-invalidation messages
  to be dropped.
- **A global/external load balancer** capable of routing to both clusters' internal ingress and
  health-checking per-site (see [Verification](#verification) for the health endpoint to use). The
  reference architecture uses AWS Global Accelerator in front of two ROSA clusters; this is
  illustrative, not a hard requirement to use AWS specifically.
- **One hostname and TLS setup shared by both clusters** — identical `hostname.hostname` value on
  every site's CR, and either one certificate deployed to both clusters or two certificates sharing
  a SAN. TLS passthrough to the Keycloak pods is assumed below; the upstream guide notes other
  ingress setups are possible but doesn't provide a worked example for them.
- **RHBK Operator and Keycloak image versions pinned and matched across both clusters.** Use
  `installPlanApproval: Manual` on the Subscription (below) on both clusters so OLM never silently
  upgrades one cluster's Operator (and Keycloak version) ahead of the other's.

## Steps

### 1. Install the RHBK Operator on both clusters

Apply [`manifests/00-operator-subscription.yaml`](manifests/00-operator-subscription.yaml)
identically on **both** clusters:

```bash
oc apply -f manifests/00-operator-subscription.yaml --context=cluster-a
oc apply -f manifests/00-operator-subscription.yaml --context=cluster-b
```

This creates the `keycloak` namespace, an `OperatorGroup` scoping the Operator to it, and a
`Subscription` pulling `rhbk-operator` from the `redhat-operators` catalog on channel
`stable-v26.6` (this repo's RHBK baseline), with manual install-plan approval. Approve the
resulting `InstallPlan` on each cluster:

```bash
oc get installplan -n keycloak --context=cluster-a
oc patch installplan <name> -n keycloak --context=cluster-a --type merge -p '{"spec":{"approved":true}}'
# repeat for cluster-b
```

Wait for the Operator's ClusterServiceVersion to report `Succeeded` on both clusters before
continuing:

```bash
oc get csv -n keycloak --context=cluster-a
oc get csv -n keycloak --context=cluster-b
```

### 2. Provision the shared database

Stand up (or point at) one Postgres instance with synchronous cross-site replication — a primary
in cluster A's availability zone and a synchronously-replicated reader in cluster B's, reachable
by hostname/IP from **both** clusters on port 5432. This step is infrastructure outside Keycloak's
own scope; follow your database vendor's or cloud provider's synchronous cross-AZ/cross-region
replication setup, and confirm the latency prerequisite above against the real link before
proceeding.

Create the database and a `keycloak` user/schema it can use, then record the real hostname in
place of `shared-db.example.com` in both CRs (step 4).

### 3. Create the DB credentials secret on both clusters

Edit the password in [`manifests/01-db-secret.yaml`](manifests/01-db-secret.yaml) (it ships with a
placeholder — do not apply it as-is), then apply the same secret to both clusters:

```bash
oc apply -f manifests/01-db-secret.yaml --context=cluster-a
oc apply -f manifests/01-db-secret.yaml --context=cluster-b
```

Also create the shared TLS secret (`keycloak-tls-secret`, referenced by the CRs in step 4) on both
clusters, using the shared certificate from the prerequisites:

```bash
oc create secret tls keycloak-tls-secret --cert=tls.crt --key=tls.key -n keycloak --context=cluster-a
oc create secret tls keycloak-tls-secret --cert=tls.crt --key=tls.key -n keycloak --context=cluster-b
```

### 4. Deploy the Keycloak CR on each cluster

Before applying, edit both manifests to replace the placeholder `hostname.hostname` and `db.url`
values with your real hostname and database address — **these two fields must be identical across
both files**. Then apply the cluster-specific CR to its matching cluster:

```bash
oc apply -f manifests/02-keycloak-cr-site-a.yaml --context=cluster-a
oc apply -f manifests/02-keycloak-cr-site-b.yaml --context=cluster-b
```

The only field that's supposed to differ between the two files is
`additionalOptions.cache-embedded-cluster-name` (`CLUSTER_A` vs `CLUSTER_B`) — every other field,
especially `hostname.hostname` and `db.url`, must match exactly, since both CRs describe nodes of
the *same* logical deployment rather than two independent ones.

### 5. Wire up the global load balancer

Point your external/global load balancer at both clusters' internal ingress for the
`keycloak.example.com` hostname, so it can route live traffic to either site. Configure its health
check against the **`/lb-check`** endpoint (see [Verification](#verification)) — not
`/health/ready`, which is a per-pod, in-cluster readiness probe and isn't meant for external,
site-level health checking.

## Verification

Once both CRs report ready (`oc get keycloak keycloak -n keycloak --context=cluster-a` /
`...cluster-b`, watching the `Ready` condition), confirm the deployment is actually behaving as a
single multi-cluster v2 deployment rather than two unrelated single-cluster ones:

1. **Per-site health**: `curl https://keycloak.example.com/lb-check` through each cluster's
   internal ingress individually (bypassing the global LB) should return `200`/`UP` for each site
   independently.
2. **Shared state across sites**: log in via the global LB hostname, note which site's pod served
   the login (`X-Forwarded-For`/pod logs), then make an authenticated request that the global LB
   routes to the *other* site. It should succeed without re-authentication — proof the session,
   stored in the shared database rather than a per-cluster cache, is visible from both sites.
3. **No cross-site Infinispan dependency**: confirm neither cluster has an `Infinispan` custom
   resource, cross-site JGroups configuration, or Infinispan-targeted load-balancer health check
   left over — multi-cluster v2 shouldn't need any of them. (If migrating from a v1/multi-site
   deployment, the migration guide has you remove these explicitly.)
4. **Database load**: watch the shared database's CPU and write IOPS after cutting traffic over —
   Keycloak's own guidance is to expect roughly double the CPU usage and write IOPS compared to a
   single-cluster (non-stateless) deployment, since auth sessions and action tokens now persist to
   the database on every request that used to only touch an in-memory cache.
5. **Background-job failover** (optional, destructive): take one cluster fully offline and confirm
   scheduled/background jobs (e.g. a Workflow from Chapter 10, if reused here) continue running —
   on the *other* cluster — rather than stopping. This is the one place active/passive failover
   behavior should be visible; request-serving traffic to the surviving cluster should be
   unaffected throughout.

## Caveats

- **Not executed live.** No second OpenShift cluster was available to this project; every step and
  manifest above is written directly from Keycloak's own Operator v2 deployment guide and concepts
  docs, but has not been run end-to-end. Treat this as a verified-on-paper starting point, not a
  tested procedure — run it against real infrastructure before trusting it in production.
- **RHBK's own "supported" version boundary is unconfirmed.** Upstream Keycloak documents
  `stateless` as supported (non-preview, still disabled-by-default) starting at **26.8.0**. RHBK's
  own exact version number for "supported" status could not be confirmed here —
  `docs.redhat.com` returned HTTP 403 to this project's automated research tooling. RHBK's latest
  released stream as of this repo's writing is 26.6; verify against the Red Hat Customer Portal's
  RHBK 26.6+ Operator/HA guides directly (with a logged-in browser session) before relying on this
  feature's support status for a real RHBK deployment.
- **Database HA mechanics are out of Keycloak's scope.** How the database vendor achieves
  synchronous cross-site replication and writer promotion on failure is explicitly left to the
  database vendor by Keycloak's own docs — this runbook assumes Postgres (Keycloak's own worked
  example) but doesn't prescribe a specific replication topology beyond the latency requirement.
- **The "Multi-Cluster v2 Enablement Session" referenced by this project's source feature list
  could not be located** in any public, primary-source material (keycloak.org, the keycloak/keycloak
  GitHub repo, or Red Hat's public documentation and search). If that material exists as a private
  recording or internal Red Hat deck, it should be supplied directly rather than assumed equivalent
  to the public docs this runbook is built from.

## Sources

- [Multi-cluster v2: concepts](https://www.keycloak.org/high-availability/multi-cluster-v2/concepts)
- [Multi-cluster v2: introduction](https://www.keycloak.org/high-availability/multi-cluster-v2/introduction)
- [Multi-cluster v2: deploy on Kubernetes/OpenShift](https://www.keycloak.org/high-availability/multi-cluster-v2/deploy-keycloak-kubernetes)
- [Migrate from multi-site v1 to multi-cluster v2](https://www.keycloak.org/high-availability/multi-cluster-v2/migrate-from-v1-to-v2)
- [Multi-cluster v2 and stateless mode (Keycloak blog)](https://www.keycloak.org/2026/07/multi-cluster-v2-and-stateless-mode)
- [Keycloak 26.8.0 release notes](https://github.com/keycloak/keycloak/blob/26.8.0/docs/documentation/release_notes/topics/26_8_0.adoc)
- [Does Keycloak support active-active deployments? (keycloak/keycloak#26440)](https://github.com/keycloak/keycloak/discussions/26440)
- RHBK Operator installation (OperatorHub/Subscription manifest shape, `rhbk-operator` name,
  `redhat-operators` catalog, `stable-v26.x` channel convention) — Red Hat build of Keycloak
  Operator Guide
- Full research trail: [`wayfinder/research/14-findings.md`](../wayfinder/research/14-findings.md)
