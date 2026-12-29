package org.keycloak.features.testframework;

import java.util.List;

import org.junit.jupiter.api.Assertions;
import org.junit.jupiter.api.Test;
import org.keycloak.representations.idm.UserRepresentation;
import org.keycloak.testframework.annotations.InjectRealm;
import org.keycloak.testframework.annotations.InjectUser;
import org.keycloak.testframework.annotations.KeycloakIntegrationTest;
import org.keycloak.testframework.realm.ManagedRealm;
import org.keycloak.testframework.realm.ManagedUser;
import org.keycloak.testframework.realm.RealmConfig;
import org.keycloak.testframework.realm.RealmConfigBuilder;
import org.keycloak.testframework.realm.UserConfig;
import org.keycloak.testframework.realm.UserConfigBuilder;

/**
 * Proves the Keycloak Test Framework (GA, replacing the Arquillian-based testsuite, since 26.6):
 * {@code @KeycloakIntegrationTest} starts a real Keycloak server for this class, {@code @InjectRealm}/
 * {@code @InjectUser} declaratively provision a realm and a user in it, and the test asserts against
 * them through the Admin REST client — no manual server bootstrap, container, or teardown code.
 */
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
        @Override
        public RealmConfigBuilder configure(RealmConfigBuilder realm) {
            return realm.name("test-framework-demo");
        }
    }

    public static class DemoUser implements UserConfig {
        @Override
        public UserConfigBuilder configure(UserConfigBuilder user) {
            return user.username("alice-tf")
                    .password("alice-tf-password")
                    .name("Alice", "TestFramework");
        }
    }
}
