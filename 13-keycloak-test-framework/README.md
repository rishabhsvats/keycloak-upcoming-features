# Chapter 13: Keycloak Test Framework

The **Keycloak Test Framework** is a JUnit 5/6-based testing library for Keycloak and its
extensions. It replaces the legacy **Arquillian**-based testsuite, which the Keycloak project has
now deprecated: Arquillian is no longer actively maintained, its test execution model is
complicated, and its learning curve is steep. The Test Framework reached **full support with
Keycloak 26.6.0** — the same stream this repo's base stack already pins to — so, unlike several
earlier chapters, this one needs no community-Keycloak fallback.

This is a **developer-facing** feature, not a runtime one: there's no realm config or REST
endpoint to exercise against the shared base stack. Instead, this chapter is a small, **standalone**
Maven test module (`13-keycloak-test-framework/`) that uses the Test Framework to start its own
disposable Keycloak server, provision a realm and a user, and assert against them — proving the
framework actually works, with exact commands to run it and see it pass.

The framework handles Keycloak's whole lifecycle for you: a `@KeycloakIntegrationTest` class gets a
real Keycloak server started and stopped automatically; `@InjectRealm`/`@InjectUser` fields
declaratively provision a realm and a user in it (and clean them up afterwards); tests just declare
what they want and assert against the result through the Admin REST client — no manual
`docker run`/`podman run`, no hand-rolled startup polling, no teardown code.

## The sample

[`pom.xml`](pom.xml) wires up the framework via its BOM:

```xml
<properties>
    <keycloak.version>26.6.4</keycloak.version>
</properties>

<dependencyManagement>
    <dependencies>
        <dependency>
            <groupId>org.keycloak.testframework</groupId>
            <artifactId>keycloak-test-framework-bom</artifactId>
            <version>${keycloak.version}</version>
            <scope>import</scope>
            <type>pom</type>
        </dependency>
    </dependencies>
</dependencyManagement>

<dependencies>
    <dependency>
        <groupId>org.keycloak.testframework</groupId>
        <artifactId>keycloak-test-framework-core</artifactId>
        <scope>test</scope>
    </dependency>
</dependencies>
```

`keycloak-test-framework-core` alone is enough for realm/user/admin-client assertions; it also
carries the Surefire `argLine` flags (JBoss log manager, Quarkus's `ForkJoinWorkerThreadFactory`,
etc.) the framework needs to boot Keycloak inside the test JVM's process tree.

[`ChapterThirteenTestFrameworkTest.java`](src/test/java/org/keycloak/features/testframework/ChapterThirteenTestFrameworkTest.java):

```java
@KeycloakIntegrationTest
public class ChapterThirteenTestFrameworkTest {

    @InjectRealm(config = DemoRealm.class)
    ManagedRealm realm;

    @InjectUser(config = DemoUser.class)
    ManagedUser user;

    @Test
    public void realmIsProvisionedWithDemoUser() {
        Assertions.assertEquals("test-framework-demo", realm.getName());

        List<UserRepresentation> found = realm.admin().users().search(user.getUsername());
        Assertions.assertEquals(1, found.size());
        Assertions.assertEquals("alice-tf", found.get(0).getUsername());
        Assertions.assertTrue(found.get(0).isEnabled());
    }

    public static class DemoRealm implements RealmConfig {
        public RealmConfigBuilder configure(RealmConfigBuilder realm) {
            return realm.name("test-framework-demo");
        }
    }

    public static class DemoUser implements UserConfig {
        public UserConfigBuilder configure(UserConfigBuilder user) {
            return user.username("alice-tf").password("alice-tf-password").name("Alice", "TestFramework");
        }
    }
}
```

`@KeycloakIntegrationTest` is what triggers the whole server lifecycle; `config` classes
(`RealmConfig`/`UserConfig`) are the declarative, reusable way to describe exactly what a test
needs, built with the same fluent `RealmConfigBuilder`/`UserConfigBuilder` API the framework uses
internally. No `@BeforeAll`/`@AfterAll` boilerplate, no explicit cleanup call: the realm (and the
user inside it) are torn down automatically once the class's tests finish.

## Running it

This module is **isolated from the base stack** — it manages its own Keycloak instance only for
the duration of the test run, so there's no `podman-compose up` step here.

```
cd 13-keycloak-test-framework
mvn test
```

Expected output (abridged):

```
...
INFO  [managed.keycloak] ... Keycloak 26.6.4 on JVM (powered by Quarkus ...) started in 7.4s. Listening on: http://localhost:8080
INFO  [org.keycloak.testframework.server.DistributionKeycloakServerSupplier] Keycloak test server started in 13,040 ms
...
Tests run: 1, Failures: 0, Errors: 0, Skipped: 0
```

By default the framework runs Keycloak in **`distribution` mode**: it downloads and unzips a real
Keycloak server distribution (cached under `<system temp dir>/kc-test-framework/`, re-used across
runs unless the zip changes) and starts it as an external process on `localhost:8080`, backed by an
in-memory H2 database (`dev-mem`, also the default). No containers, no external database, and
nothing is left running or needs cleaning up afterwards — the server, realm, and user are all torn
down when the test class finishes.

## Key facts

- **Version-pinned via the BOM, not an image.** Unlike every other chapter in this repo, there's no
  `registry.redhat.io`/`quay.io` image to pull — the framework is a plain Maven dependency, version
  pinned by importing `keycloak-test-framework-bom` into `<dependencyManagement>`. This chapter pins
  `26.6.4` (the latest `26.6.x` patch on Maven Central as of writing) to match the rest of this
  project's RHBK 26.6 baseline, rather than the `26.8.2` community fallback other chapters use for
  features not yet in RHBK 26.6 — the Test Framework doesn't need that fallback since it's fully
  supported as of 26.6.0.
- **`config` classes, not inline setup.** `RealmConfig`/`UserConfig` implementations are the
  intended way to describe what a test needs; they compose via the same `RealmConfigBuilder`/
  `UserConfigBuilder` fluent API used for one-off, in-test mutations (e.g.
  `managedRealm.addUser(...)`), and the framework re-creates a shared (`GLOBAL`-lifecycle) resource
  automatically if a later test class asks for different config than what's already running.
- **Resource lifecycles are explicit and default to `CLASS`.** A `@InjectRealm`/`@InjectUser`
  field defaults to being shared across all test methods in the class and re-created per class; set
  `lifecycle = LifeCycle.METHOD` for a fresh instance per test method, or `LifeCycle.GLOBAL` to
  share one instance across *all* test classes in the run (fastest, but tests must clean up after
  themselves — see `ManagedRealm.dirty()`/`updateWithCleanup(...)` in the upstream docs).
  `distribution` mode is the slow part here (~13s of server boot per run); the framework keeps that
  one server running across test classes within a run by default, and `KC_TEST_SERVER_REUSE=true`
  lets it survive across separate `mvn test` invocations too.
- **Pluggable server/database/browser backends, selected by environment variable, not code.**
  `KC_TEST_SERVER=embedded` runs Keycloak inside the test JVM instead of as an external process;
  `KC_TEST_SERVER=remote` targets an already-running Keycloak on `localhost:8080` instead of
  starting one. `KC_TEST_DATABASE=postgres` (etc.) swaps `dev-mem` for a Testcontainers-backed
  database — but needs the matching `keycloak-test-framework-db-<name>` module added as a
  dependency first; `keycloak-test-framework-core` only bundles `dev-mem`, `dev-file`, and
  `remote`. None of this needs a line of test code to change.
- **Extension modules add more injectables, each its own Maven dependency.** This sample only
  needed `keycloak-test-framework-core` (realms, users, the Admin REST client). Separate
  dependencies add `@InjectOAuthClient` for driving OAuth/OIDC flows
  (`keycloak-test-framework-oauth`), `@InjectPage`/`@InjectWebDriver` for Selenium-driven login-page
  tests (`keycloak-test-framework-ui`), and `@InjectRunOnServer` for executing code directly inside
  the running Keycloak server, past what the Admin REST API exposes
  (`keycloak-test-framework-remote`).

## Sources

- [Deprecating Arquillian Testsuite, Keycloak Test Framework Full Support](https://www.keycloak.org/2026/02/deprecating-arquillian-and-keycloak-test-framework-support)
- [Keycloak 26.6.0 released](https://www.keycloak.org/2026/04/keycloak-2660-released)
- [`test-framework/docs/GETTING_STARTED.md`](https://github.com/keycloak/keycloak/blob/main/test-framework/docs/GETTING_STARTED.md)
- [`test-framework/docs/WRITING_TESTS.md`](https://github.com/keycloak/keycloak/blob/main/test-framework/docs/WRITING_TESTS.md)
- [`test-framework/docs/RUNNING_TESTS.md`](https://github.com/keycloak/keycloak/blob/main/test-framework/docs/RUNNING_TESTS.md)
- [`test-framework/docs/CONFIG.md`](https://github.com/keycloak/keycloak/blob/main/test-framework/docs/CONFIG.md)
