/*
 * Copyright (c) 2024 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.rest.controller;

import de.bluewhale.sabi.security.TokenAuthenticationService;
import de.bluewhale.sabi.util.TestDataFactory;
import org.junit.jupiter.api.BeforeEach;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.web.server.LocalServerPort;
import org.springframework.boot.testcontainers.service.connection.ServiceConnection;
import org.springframework.web.client.RestClient;
import org.testcontainers.containers.MariaDBContainer;
import org.testcontainers.junit.jupiter.Container;

import static de.bluewhale.sabi.util.TestContainerVersions.MARIADB_12_2_2;

/**
 * Contains stuff that each ControllerTests uses
 */
public abstract class CommonTestController {

	@LocalServerPort
	private int port;

	protected RestClient restClient;

	/** Shared token service bean — used to mint valid JWTs for the tests below. */
	@Autowired
	protected TokenAuthenticationService tokenAuthService;

	@BeforeEach
	public void initRestClient() {
		if (restClient == null) {
			String url = String.format("http://localhost:%d/sabi", port);
			restClient = RestClient
					.builder()
					.baseUrl(url) // Dynamischer Port
					.build();
		}
	}

	protected TestDataFactory testDataFactory = TestDataFactory.getInstance();

	/*
     	NOTICE This Testclass initializes a MariaDB Testcontainer solely to satisfy the
        Spring Boot context initialization of JPAConfig. We do not rely on the database
        itself: for test-layer isolation all repositories are mocked (see each concrete
        controller test). This is a deliberate, documented deviation from the Module/API
        category target (no infrastructure dependencies) -- keeping the full web context
        tests security filters, JWT handling and (de)serialization for real. See
        TEST_ARCHITECTURE.md, section "Module/API", before touching this class.
    */

	@Container
	@ServiceConnection
	// This does the trick. Spring Autoconfigures itself to connect against this container data requests-
	static MariaDBContainer<?> mariaDBContainer = new MariaDBContainer<>(MARIADB_12_2_2).withDatabaseName("sabi");

}
