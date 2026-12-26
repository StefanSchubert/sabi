/*
 * Copyright (c) 2024 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.persistence;

import de.bluewhale.sabi.persistence.model.UserEntity;
import de.bluewhale.sabi.persistence.repositories.UserRepository;
import de.bluewhale.sabi.util.TestContainerVersions;
import org.junit.jupiter.api.AfterAll;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Tag;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.boot.testcontainers.service.connection.ServiceConnection;
import org.springframework.test.annotation.DirtiesContext;
import org.springframework.transaction.annotation.Transactional;
import org.testcontainers.containers.MariaDBContainer;
import org.testcontainers.junit.jupiter.Container;
import org.testcontainers.junit.jupiter.Testcontainers;

import java.util.List;

import static org.assertj.core.api.Assertions.assertThat;
import static org.junit.jupiter.api.Assertions.assertFalse;


/**
 * Just a minimalisitc Blueprint Setup to demontrate the usage
 * of TestContainer in Repository Tests
 *
 * To work with Testcontainers I added the following maven dependencies
 * <pre>
 *        &lt;dependency&gt;
 *             &lt;groupId&gt;org.springframework.boot&lt;/groupId&gt;
 *             &lt;artifactId&gt;spring-boot-testcontainers&lt;/artifactId&gt;
 *             &lt;scope&gt;test&lt;/scope&gt;
 *         &lt;/dependency&gt;
 *
 *         &lt;dependency&gt;
 *             &lt;groupId&gt;org.testcontainers&lt;/groupId&gt;
 *             &lt;artifactId&gt;junit-jupiter&lt;/artifactId&gt;
 *             &lt;version&gt;${junit.testcontainer.version}&lt;/version&gt;
 *             &lt;scope&gt;test&lt;/scope&gt;
 *         &lt;/dependency&gt;
 *
 *         &lt;dependency&gt;
 *             &lt;groupId&gt;org.testcontainers&lt;/groupId&gt;
 *             &lt;artifactId&gt;mariadb&lt;/artifactId&gt;
 *             &lt;version&gt;${mariadb.testcontainer.version}&lt;/version&gt;
 *             &lt;scope&gt;test&lt;/scope&gt;
 *         &lt;/dependency&gt;
 *</pre>
 */
@Testcontainers
@SpringBootTest
@Tag("IntegrationTest")
@DirtiesContext
@Transactional
// DirtiesContext: Spring context is refreshed after the test class is executed,
// which includes reinitializing the HikariCP datasource (which is defined at spring level, while the testcontainer is not)
public class TestContainerSampleTest implements TestContainerVersions {

    @Container
    @ServiceConnection // This does the trick. Spring Autoconfigures itself to connect against this container data requests-
    static MariaDBContainer<?> mariaDBContainer = new MariaDBContainer<>(MARIADB_12_2_2).withDatabaseName("sabi");

    @Autowired
    UserRepository userRepository;

    @BeforeEach
    public void setUp() {
        // Flyway migrates automatically on Spring context startup via FlywayMigrationInitializer
    }

    @AfterAll
    static void cleanup() {
        mariaDBContainer.stop();
    }

    @Test
    void connectionEstablished(){
        assertThat(mariaDBContainer.isCreated());
        assertThat(mariaDBContainer.isRunning());
    }

    @Test
    void hasStoredUsers() throws Exception {
        List<UserEntity> userEntityList = userRepository.findAll();
        assertFalse(userEntityList.isEmpty());
    }

}
