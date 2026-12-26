/*
 * Copyright (c) 2024 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi;

import org.junit.platform.suite.api.IncludeTags;
import org.junit.platform.suite.api.SelectPackages;
import org.junit.platform.suite.api.Suite;

/**
 * API category: the outward-facing REST interface (HTTP behavior, serialization,
 * security filters, error handling). The service and persistence layer behind the
 * controllers is mocked; a Spring Boot web context and a MariaDB Testcontainer are
 * started to satisfy JPA auto-configuration — see the NOTICE in
 * {@code CommonTestController} and TEST_ARCHITECTURE.md.
 *
 * <p>Run with: {@code mvn test -Dtest=ModuleTestSuite}.
 */
@Suite
// Root package + tag filter selects exactly the Module-Test members
// (all currently in de.bluewhale.sabi.rest.controller).
@SelectPackages("de.bluewhale.sabi")
@IncludeTags("ModuleTest")
public class ModuleTestSuite {
	// This class stays empty. It only holds the annotations above.
}
