# Research findings: 2-OpenShift-cluster Multi-cluster v2 / stateless mode runbook

Research for [issue #16](https://github.com/rishabhsvats/keycloak-upcoming-features/issues/16), child of [map issue #1](https://github.com/rishabhsvats/keycloak-upcoming-features/issues/1). Feeds Chapter 14's runbook. All facts below are sourced from keycloak.org official docs, the keycloak/keycloak GitHub repo, and Red Hat Customer Portal / docs.redhat.com, except where noted.

## 1. Operator CR fields that enable stateless mode

There is **no `spec.unsupported` field or dedicated "stateless mode" toggle** — stateless mode is a Keycloak **feature flag**, exposed on the Operator CR the same way any feature is:

```yaml
spec:
  features:
    enabled:
      - stateless
```

This is disabled by default and must be explicitly enabled. On an optimized custom image, `stateless` is a **build-time** option, so the image must be rebuilt with `--features=stateless` in the build command before the CR can enable it at runtime.

A second required CR field identifies each cluster/site uniquely via `additionalOptions`:

```yaml
spec:
  additionalOptions:
    - name: cache-embedded-cluster-name
      value: <CLUSTER_NAME_HERE>   # e.g. CLUSTER1 on site A, CLUSTER2 on site B
```

Full example CR from the official Operator v2 deployment guide (fields relevant to stateless/multi-cluster v2 only):

```yaml
apiVersion: k8s.keycloak.org/v2beta1
kind: Keycloak
spec:
  hostname:
    hostname: <KEYCLOAK_URL_HERE>   # must be identical on every site
  db:
    vendor: postgres
    url: jdbc:postgresql://<DATABASE_URL_HERE>:5432/keycloak
    poolMinSize: 30
    poolInitialSize: 30
    poolMaxSize: 30
    usernameSecret: {...}
    passwordSecret: {...}
  features:
    enabled:
      - stateless
  additionalOptions:
    - name: cache-embedded-cluster-name
      value: <CLUSTER_NAME_HERE>
    - name: log-console-output
      value: json
    - name: metrics-enabled
      value: 'true'
    - name: db-tls-mode
      value: verify-server
  instances: 3
```

Migrating an existing v1 (multi-site) CR to v2 means: replace `--features=multi-site` with `--features=stateless`, add `cache-embedded-cluster-name`, and **remove** `cache-remote-host`, `cache-remote-port`, `cache-remote-username`, `cache-remote-password` from `additionalOptions` (these were the v1 external-Infinispan connection options).

One operational caveat found in the 26.8.0 release notes: `login-failures:v1` (the old in-memory brute-force tracking) is **incompatible** with the `stateless` feature — stateless mode persists login-failure data to the database instead.

Sources:
- https://www.keycloak.org/high-availability/multi-cluster-v2/deploy-keycloak-kubernetes
- https://www.keycloak.org/high-availability/multi-cluster-v2/migrate-from-v1-to-v2
- https://github.com/keycloak/keycloak/blob/26.8.0/docs/documentation/release_notes/topics/26_8_0.adoc
- https://github.com/keycloak/keycloak/issues/50871 (tracks the `STATELESS` flag moving from `Type.PREVIEW` to `Type.DISABLED_BY_DEFAULT`)

## 2. Shared external database across the two OpenShift clusters

Multi-cluster v2 requires **one logical, synchronously-replicated database reachable from both clusters** — not a per-cluster database with application-level replication. Quotes:

- "Multiple Keycloak clusters share a synchronously replicated database." — concepts page
- "A synchronously replicated database ensures that data written in one site is always available in the other site." "If the writer instance fails, the database can promote a reader instance in the same or other site to be the new writer." — concepts page

The reference deployment (`introduction` page) is explicit about topology: **a primary DB instance in one availability zone with a synchronously replicated reader in the second availability zone** (i.e., one database cluster spanning both sites' AZs, not two independent databases). Supported topology called out: "Two OpenShift single-AZ clusters, in the same AWS Region."

Latency requirements for the DB link: "A round-trip latency of less than 5 ms is suggested and below 10 ms is required." A commit-latency threshold of the same magnitude applies for synchronous replication to be viable.

The CR must point every cluster's Keycloak nodes at the same `db.url`, and the Operator guide bumps the connection pool substantially (`poolMinSize`/`poolInitialSize`/`poolMaxSize: 30`) because "with the stateless feature, authentication sessions and action tokens are stored in the database, which increases database load" — plan for "approximately double the CPU usage and write IOPS compared to v1."

Database HA/failover mechanics themselves (how the DB vendor achieves synchronous cross-AZ/cross-site replication and promotes a new writer) are explicitly **outside Keycloak's scope** — the guide says this "must be validated with the database vendor." PostgreSQL is used as the worked example; third-party (non-primary-source) writeups mention YugabyteDB/Aurora DSQL as alternatives for multi-region synchronous replication, but this is not confirmed by Keycloak's own docs and is noted here only for completeness — **unconfirmed from a primary source**.

Sources:
- https://www.keycloak.org/high-availability/multi-cluster-v2/concepts
- https://www.keycloak.org/high-availability/multi-cluster-v2/introduction
- https://www.keycloak.org/high-availability/multi-cluster-v2/deploy-keycloak-kubernetes
- https://www.keycloak.org/high-availability/multi-cluster-v2/migrate-from-v1-to-v2

## 3. Is external/shared Infinispan still required?

**No — it is fully removed from the architecture in stateless/multi-cluster v2.** This is the headline simplification over v1:

- "This setup does not require an external Infinispan cluster." — concepts page
- v2 "simplifies the deployment architecture by removing Infinispan, its cross-site replication, the fencing automation, and Infinispan-specific monitoring." — migrate-from-v1-to-v2 page

Each Keycloak node still runs an **embedded** (in-process, non-cross-site) Infinispan cache for local performance — frequently read realm/authorization metadata is "cached in the embedded caches of each Keycloak cluster," with cache invalidation *within* a cluster using embedded work caches, and invalidation *between* independent clusters propagated via a **database-backed outbox mechanism**, not Infinispan cross-site replication. Cached realm info also has a 1-hour TTL as a safety net against missed invalidations.

The v1-to-v2 migration explicitly deletes the external Infinispan `Cache` CRs, the `Infinispan` CR, and related secrets, and tells operators to remove load-balancer health checks that target Infinispan endpoints.

Sources:
- https://www.keycloak.org/high-availability/multi-cluster-v2/concepts
- https://www.keycloak.org/high-availability/multi-cluster-v2/migrate-from-v1-to-v2
- https://www.keycloak.org/high-availability/introduction

## 4. Feature status and minimum version (upstream Keycloak and RHBK)

- **Upstream Keycloak**: `stateless` (multi-cluster v2) was introduced as **Preview in Keycloak 26.7** ("Starting with Keycloak 26.7... available as a preview" — keycloak.org blog, July 2026) and was **promoted from Preview to Supported in Keycloak 26.8.0** ("multi-cluster v2 and the `stateless` feature are promoted from preview to supported... The feature is disabled by default and can be enabled with `--features=stateless`." — 26.8.0 release notes). Multi-cluster v1 (`multi-site`) is simultaneously marked **deprecated**, "will be removed in a future major release."
- **RHBK**: a Red Hat Developer article states RHBK **26.4** already introduced a "stateless HA" capability for on-prem/private-DC and non-AWS-cloud deployments (ahead of upstream's 26.7 preview labelling) — this is a secondary (Red Hat Developer blog) source, not the RHBK product docs themselves, so treat the exact RHBK version/support-level mapping as **not fully confirmed from primary RHBK documentation**; RHBK's own versioned docs site (docs.redhat.com) returned 403 to automated fetch during this research and could not be directly quoted. RHBK's latest released stream as of this research is 26.6 per this repo's own README.
- As of 26.8.0, only upstream keycloak.org docs confirm "supported" (non-preview) status; no RHBK-specific "supported" statement could be directly quoted from docs.redhat.com in this research pass.

**Unconfirmed**: exact RHBK version number where `stateless`/multi-cluster v2 becomes fully supported (vs. preview/tech-preview) in Red Hat's own support terms — docs.redhat.com pages for the relevant RHBK Operator/HA guides returned HTTP 403 to the fetch tool used here and must be re-checked by a human with portal access, or via `access.redhat.com` search in a browser.

Sources:
- https://www.keycloak.org/2026/07/multi-cluster-v2-and-stateless-mode
- https://github.com/keycloak/keycloak/blob/26.8.0/docs/documentation/release_notes/topics/26_8_0.adoc
- https://github.com/keycloak/keycloak/issues/50871
- https://github.com/keycloak/keycloak/pull/52728
- https://developers.redhat.com/articles/2026/10/21/high-availability-for-everyone-with-multi-site-red-hat-build-of-keycloak-on-red-hat-openshift (secondary/Red Hat blog, not product docs — flagged above)

## 5. Networking/ingress prerequisites for the two OpenShift clusters

From the official Operator v2 deployment guide and concepts/introduction pages:

- **Low-latency link between sites** is the hard requirement, expressed in DB terms: "A round-trip latency of less than 5 ms is suggested and below 10 ms is required," with the same thresholds for commit latency, "since each request can potentially involve multiple interactions between the sites."
- **Synchronized clocks** across all nodes/clusters: "A clock skew of more than 10 seconds between clusters can cause cache invalidation messages to not be delivered."
- **Per-cluster internal load balancing**: each OpenShift cluster needs its own internal load balancing (ingress) wired to Keycloak's startup/liveness/readiness probes.
- **External/global load balancer in front of both clusters**, routing to both sites and probing site-level health via the `/lb-check` endpoint (not `/health/ready`, which is per-node and used for in-cluster/Kubernetes probing only). The v1-to-v2 migration explicitly says to remove any LB health checks that used to target Infinispan endpoints.
- The reference architecture names a concrete global-LB mechanism (secondary detail from the same first-party pages' prerequisite discussion): "AWS Global Accelerator, sending traffic to both ROSA clusters" for the AWS/ROSA example — illustrative of the kind of global LB needed, not a hard requirement to use AWS specifically.
- **Identical public hostname across sites**: `spec.hostname.hostname` must be "the same public URL on every site," using either identical TLS certs or a shared SAN across both clusters' certs.
- A **TLS-passthrough** ingress setup is assumed by the worked example but the guide notes "not limited to this configuration."
- No service-mesh requirement is mentioned anywhere in the primary sources reviewed; no explicit firewall port list beyond "the database must be reachable from all Keycloak nodes in all clusters" and standard HTTPS/DB ports implied by the example CR (Postgres 5432, Keycloak management/health ports).

Sources:
- https://www.keycloak.org/high-availability/multi-cluster-v2/deploy-keycloak-kubernetes
- https://www.keycloak.org/high-availability/multi-cluster-v2/introduction
- https://www.keycloak.org/high-availability/multi-cluster-v2/concepts
- https://www.keycloak.org/high-availability/multi-cluster-v2/migrate-from-v1-to-v2

## 6. Worked examples / reference architecture / "Multi-Cluster v2 Enablement Session"

Primary sources found:
- **keycloak.org Operator v2 deployment guide** (`deploy-keycloak-kubernetes`) — the closest thing to an official worked example; gives a full example CR, prerequisites, and a bare-metal/VM counterpart guide ("A new deployment guide for bare-metal and VM environments is now available alongside the existing Kubernetes guide" per 26.8.0 release notes).
- **keycloak.org introduction page** names a concrete reference topology: "Two OpenShift single-AZ clusters, in the same AWS Region," provisioned with ROSA (Red Hat OpenShift Service on AWS), each with a highly-available Postgres (primary + synchronously replicated reader across AZs) and AWS Global Accelerator in front.
- **RHBK 26.4 High Availability Guide**, Chapter 3 "Multi-cluster deployments," at `docs.redhat.com/en/documentation/red_hat_build_of_keycloak/26.4/html/high_availability_guide/multi-cluster-introduction-`, describes the (v1-era, now superseded by v2) tested reference configuration: "Two OpenShift single-AZ clusters in the same AWS Region, provisioned with ROSA HCP, with all worker nodes in a single Availability Zone, running OpenShift version 4.17." This page is v1/multi-site-flavored (pre-dates the v2 rename) — useful for OpenShift-specific operational detail but should be cross-checked against the v2 concepts/migration pages for current field names.
- **"Multi-Cluster v2 Enablement Session"**: this exact literal phrase was **not found** in any primary source searched (keycloak.org, GitHub, docs.redhat.com, access.redhat.com, or general web search). It is referenced only inside this project's own `keycloak-26-feature-highlights.md` and the GitHub issue text itself — i.e., it appears to be a citation this project's issue author expected to exist but which could not be located as a findable public artifact (conference talk, webinar recording, or Red Hat enablement deck). **This should be treated as unconfirmed/not-found**; if the author has a private recording or Red Hat Partner/internal-only session, that would need to be supplied directly rather than discovered via public search.

Sources:
- https://www.keycloak.org/high-availability/multi-cluster-v2/deploy-keycloak-kubernetes
- https://www.keycloak.org/high-availability/multi-cluster-v2/introduction
- https://docs.redhat.com/en/documentation/red_hat_build_of_keycloak/26.4/html/high_availability_guide/multi-cluster-introduction- (title/URL found via search; full page content not directly fetchable — docs.redhat.com returned 403 to the automated fetch tool used in this research, so this citation is confirmed to exist but its body text was not directly quoted here)

## 7. Active-active vs. active-passive — IMPORTANT: contradicts the ticket's premise

**This could not be confirmed as stated in the ticket.** The ticket asks to find an explicit statement that multi-cluster v2/stateless "remains active-passive-oriented infrastructure, NOT full active-active." Primary-source research instead points the other way for *request serving*, with a more nuanced picture for *background jobs*:

- The official concepts diagram for multi-cluster v2 is literally captioned **"active active stateless.dio"** (image filename/caption on the concepts page).
- The keycloak.org `introduction` page describes load balancers that "distribute the load evenly across those instances" and, in the AWS reference architecture, "AWS Global Accelerator, sending traffic to both ROSA clusters" — i.e., both sites serve live traffic concurrently, not one primary/one standby.
- Most directly: in a **GitHub discussion asking "Does Keycloak support active-active deployments?"** (keycloak/keycloak#26440), Keycloak HA-docs maintainer **ahus1** (Alexander Schwartz, Red Hat) gave the accepted answer (dated Oct 14, 2026, referencing the current Single-Cluster and Multi-Cluster v2 docs): **"Both setups support active-active. With that, I'm calling this one resolved."** This is an explicit, dated, maintainer statement that as of late 2026 / Keycloak 26.8, multi-cluster v2 **is** considered active-active for traffic serving.
  - Source: https://github.com/keycloak/keycloak/discussions/26440
- The one place a passive/failover distinction *does* hold, per the concepts page, is **background jobs** (scheduled tasks), not traffic serving: "background jobs run only in one of the active clusters and are automatically redistributed to another cluster on a cluster failure" — i.e., each cluster actively serves requests, but scheduled/background work is active-passive among the clusters, failing over on cluster loss.
  - Source: https://www.keycloak.org/high-availability/multi-cluster-v2/concepts (WebFetch summary of this page's content)
- Older, now-superseded community sentiment (not a maintainer statement, Jan 2024, pre-dates multi-cluster v2) was more cautious: a non-maintainer commenter in the same discussion thread said "In the current setup I can't truly recommend active-active deployments unless you have monitoring for Infinispan..." — this reflects the v1/Infinispan-cross-site-replication era and is explicitly superseded by ahus1's 2026 answer above.

**Recommendation for the Chapter 14 runbook**: do not assert "active-passive, not active-active" as fact — the primary-source record as of Keycloak 26.8 says the opposite for request-serving traffic (both sites active-active), with only background/scheduled jobs following an active-passive-with-failover pattern. The runbook should state this nuance precisely (active-active for traffic, active-passive-with-failover for background jobs) rather than the binary framing the research ticket assumed, and should flag this as a deviation from the ticket's original premise for the issue author to confirm before the runbook is finalized.

Sources:
- https://github.com/keycloak/keycloak/discussions/26440
- https://www.keycloak.org/high-availability/multi-cluster-v2/concepts
- https://www.keycloak.org/high-availability/multi-cluster-v2/introduction

## Summary of unconfirmed items

- Exact RHBK (Red Hat build of Keycloak) version at which `stateless`/multi-cluster v2 is officially "supported" (not preview) in Red Hat's own support terms — docs.redhat.com pages returned HTTP 403 to automated fetch; needs a human with portal/browser access to confirm directly against the RHBK 26.6/26.8 Operator and HA guides.
- The literal "Multi-Cluster v2 Enablement Session" artifact — not found in any public primary source; likely needs to be supplied directly by whoever referenced it, or confirmed as non-existent/private.
- Whether non-Postgres/non-AWS-managed databases (e.g., self-hosted Postgres streaming replication, other synchronous-replication-capable RDBMS) are explicitly supported topologies — the primary docs use Postgres with vendor-agnostic language ("a highly available database with synchronous replication... validated with the database vendor") but do not enumerate a support matrix of specific database products/topologies.
