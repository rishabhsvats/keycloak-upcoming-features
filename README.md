# keycloak-upcoming-features

Hands-on chapters for the notable Keycloak/RHBK features released between 26.0 and 26.8. One `podman-compose up` brings up a seeded Red Hat build of Keycloak (RHBK) instance; each chapter extends the same base realm with exactly the config its feature needs, and proves the feature works with a curl/CLI walkthrough. See [GLOSSARY.md](GLOSSARY.md) for shared terminology, and `keycloak-26-feature-highlights.md` for the source list this project works through.

## Quickstart

```
podman-compose up
```

Then open the admin console at http://localhost:8080 and log in with `admin` / `admin`. The base realm `kc-features-demo` is imported automatically, with a `kc-basics-client` public client and two users (`alice` / `alice-password`, admin; `bob` / `bob-password`, regular user). `alice` also has a pre-seeded OTP credential — run `node generate-otp.mjs` (or `--watch` to keep one printing live) from the repo root to generate a code for her whenever a chapter's walkthrough needs one.

**Note on versions**: RHBK's latest released stream is **26.6** — there is no RHBK 26.8 yet, even though the source feature list covers upstream Keycloak features through 26.8. Chapters run against RHBK 26.6 by default; a chapter whose feature isn't yet available in RHBK 26.6 says so and uses community Keycloak (`quay.io/keycloak/keycloak:26.8.2`) instead, with a note explaining why.

## Chapters

### Authentication & Credentials
1. [Passkeys](01-passkeys/README.md)
2. [Step-up authentication](02-step-up-authentication/README.md)
3. [Recovery codes](03-recovery-codes/README.md)

### Client & Token Security
4. [DPoP](04-dpop/README.md)
5. [Federated client authentication](05-federated-client-authentication/README.md)
6. [Standard Token Exchange V2](06-token-exchange-v2/README.md)
7. [JWT Authorization Grant](07-jwt-authorization-grant/README.md)
8. [FAPI 2.0](08-fapi-2/README.md)

### Admin & Governance
9. [Fine-Grained Admin Permissions V2](09-admin-permissions-v2/README.md)
10. [Workflows (Identity Governance & Administration)](10-workflows-iga/README.md)
11. [Identity Brokering API v2](11-identity-brokering-api-v2/README.md)
20. [Organization](20-organization/README.md)

### Operations & High Availability
12. [Zero-downtime rolling updates](12-zero-downtime-rolling-updates/README.md)
13. [Keycloak Test Framework](13-keycloak-test-framework/README.md)
14. [Multi-cluster v2 / stateless mode](14-multi-cluster-v2/README.md) (runbook, not a live walkthrough)

### Interoperability & Standards
15. [SSF Transmitter support](15-ssf-transmitter/README.md)
16. [OpenID AuthZEN Authorization API 1.0](16-authzen/README.md)
17. [Native SCIM 2.0 API](17-scim/README.md)
18. [MCP Authorization Server support](18-mcp-authz-server/README.md)

### Observability & Monitoring
19. [Telemetry](19-telemetry/README.md)

## Scope

Out of scope for this project: a shared demo app/UI (chapters are README + curl walkthroughs only), features mentioned only in `keycloak-26-feature-highlights.md`'s trailing notes but not its numbered list (e.g. Rotate client secrets) — Organizations was one of these but is now covered by Chapter 20 — and a live build of chapter 14's multi-cluster deployment (it ships as a ready-to-execute runbook instead).
