# Keycloak Upcoming Features

A repo that teaches each notable Keycloak 26.0–26.8 feature hands-on: one numbered **feature chapter** per feature, each proving the feature works against a shared local RHBK instance.

## Language

**Feature chapter**:
A numbered top-level folder (e.g. `01-passkeys/`) covering exactly one feature from `keycloak-26-feature-highlights.md`, containing a `README.md` with a short context blurb, exact setup steps, and a curl/CLI walkthrough. The unit this project is built one of at a time.
_Avoid_: module, section, lesson

**Hands-on walkthrough**:
A feature chapter's proof that the feature works: concrete CLI/curl commands run against the **base stack**, with real request/response output, no SPA or backend demo app involved.
_Avoid_: demo, tutorial

**Runbook**:
A chapter's destination when a feature can't be exercised on the **base stack** — exact steps and manifests written to be executed later against real infrastructure (currently only **Multi-cluster v2**, against a 2-OpenShift-cluster deployment), not run live within this project.
_Avoid_: plan, spec (a runbook is executable steps, not a decision document)

**Base stack**:
The one shared `podman-compose.yml` (RHBK from `registry.redhat.io`, pinned to 26.8) plus one shared **base realm export**, extended incrementally as each feature chapter needs new realm/client config. Every chapter except Multi-cluster v2 runs against it.
_Avoid_: local setup, demo environment

**Base realm export**:
The single realm JSON file under version control that accumulates the realm/client/flow configuration each feature chapter adds, imported into the **base stack** on startup.
_Avoid_: seed data, demo realm

**RHBK**:
Red Hat build of Keycloak — the subscription-entitled distribution used throughout this project (`registry.redhat.io` images), as opposed to community Keycloak (`quay.io/keycloak/keycloak`). Chapters write setup steps against RHBK; most apply unchanged to community Keycloak except where a feature is RHBK/enterprise-gated.
_Avoid_: Red Hat Keycloak, Keycloak (ambiguous)

## Keycloak domain terms used across chapters

**ACR (Authentication Context Class Reference)**:
A value on a token or client policy stating which authentication method/strength was used or required; the mechanism behind **step-up authentication**.

**Step-up authentication**:
Requiring a higher **ACR** (stronger auth, e.g. 2FA) for a specific client or action beyond what the user's existing session already satisfies.

**DPoP (Demonstrating Proof-of-Possession)**:
A mechanism binding an access token to a client-held key, so a stolen token alone can't be replayed by another party.

**FAPI 2.0**:
The Financial-grade API Security Profile — a stricter, standardized set of OAuth2/OIDC client requirements (message signing, PKCE, specific response types) aimed at high-assurance use cases.

**Token Exchange V2 (Standard Token Exchange, RFC 8693)**:
The current, fully supported, same-realm, client-to-client token exchange flow — distinct from the deprecated legacy V1 flow, which also covered impersonation and cross-realm/external exchange.

**JWT Authorization Grant (RFC 7523)**:
A grant type (`urn:ietf:params:oauth:grant-type:jwt-bearer`) trading an externally-issued, signed
JWT for a Keycloak access token in one token-endpoint call. The trust anchor is an identity
provider (matched by the JWT's `iss`); the external subject must already be linked to a real
Keycloak user via a federated identity, or the grant fails. Paired with Token Exchange V2 as the
recommended replacement for the deprecated legacy external-to-internal token exchange.

**FGAP (Fine-Grained Admin Permissions) V2**:
The admin authorization model letting specific admin privileges be scoped to specific users/groups/clients/roles, instead of granting broad built-in admin roles.

**Workflows (IGA)**:
YAML-defined realm automations — user/client lifecycle tasks triggered by events, conditions, or schedules.

**SSF (Shared Signals Framework) transmitter**:
A role Keycloak can play, pushing signed Security Event Tokens (SETs) to subscribers for CAEP/RISC event profiles (e.g. a session revoked elsewhere).

**AuthZEN**:
OpenID's vendor-neutral authorization decision API, letting an external Policy Enforcement Point ask a Policy Decision Point "is this action allowed?" in a standard request/response shape.

**SCIM (System for Cross-domain Identity Management)**:
A standard protocol for provisioning users/groups into Keycloak from an external IdP or HR system; Keycloak's native support is inbound only (no outbound push).

**Persistent user sessions**:
Writing online user/client sessions to the database as well as the in-memory Infinispan cache (GA,
enabled by default since Keycloak 26) — the mechanism that lets a session outlive a node restart
or be read by a different node, underpinning **zero-downtime rolling updates**.

**Zero-downtime rolling updates**:
Upgrading a clustered Keycloak deployment one node at a time, with no node ever serving traffic it
can't handle correctly — supported and enabled by default since 26.6, built on **persistent user
sessions** plus graceful HTTP shutdown (`--shutdown-delay`/`--shutdown-timeout`). Verified for a
given config change via `kc.sh update-compatibility`.

**MCP (Model Context Protocol)**:
The wire protocol an AI client uses to talk to a remote tool/resource server. Its authorization spec
layers OAuth 2.1 on top: the MCP server is a resource server, the MCP client is an OAuth client, and
some Authorization Server issues the tokens -- the role Keycloak plays in **Chapter 18**. Keycloak
does not ship an MCP server itself.

**Resource Indicators (RFC 8707)**:
An OAuth mechanism where the client sends a `resource` parameter naming the exact resource server it
wants a token for; Keycloak narrows the token's `aud` to that value and rejects unrecognized values
with `invalid_target`. Experimental in Keycloak (flag `resource-indicators`).

**CIMD (Client ID Metadata Document)**:
An experimental Keycloak feature (flag `cimd`) letting an OAuth client identify itself by a URL
(instead of a pre-registered `client_id`) pointing at a small JSON document describing it; Keycloak
fetches that document on first use and dynamically registers the client from it.

**Stateless mode (Multi-cluster v2)**:
Storing volatile session/auth-flow state (auth sessions, action tokens, login failure counters) in the database instead of a cross-datacenter replicated Infinispan cache — the mechanism this project's **runbook** for Multi-cluster v2 demonstrates the configuration of.

**OpenTelemetry tracing**:
Server-wide (not realm-scoped) emission of distributed traces — one span tree per request, covering HTTP handling, DB queries, and transaction commits — exported over OTLP to a backend like Jaeger. Supported since Keycloak 26.1; enabled via `--tracing-enabled`, distinct from the separate, pre-existing metrics feature (`--metrics-enabled`).

**Organization**:
A tenant inside a realm — its own members, verified email domains, and (optionally) a linked identity provider — giving a single realm real multi-tenancy. GA since Keycloak 26.0, opt-in via the realm attribute `organizationsEnabled`. A member with no local credential and an email matching the organization's domain can be redirected straight to its linked IdP at login; a member who already has a local credential is not.
