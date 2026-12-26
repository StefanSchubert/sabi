/*
 * Copyright (c) 2024 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi;

import org.junit.platform.suite.api.IncludeTags;
import org.junit.platform.suite.api.SelectPackages;
import org.junit.platform.suite.api.Suite;

/**
 * Service/Component category: the service under test is REAL and not mocked,
 * its dependencies (repositories, mappers, other services) are mocked, and no
 * Spring context or database is started. Fully isolated helper/mapper/security
 * logic without component-relevant subject matter belongs to the Developer
 * category instead — see TEST_ARCHITECTURE.md.
 *
 * <p>Run with: {@code mvn test -Dtest=ServiceTestSuite}.
 */
@Suite
// Root package + tag filter selects exactly the Service-Test members.
@SelectPackages("de.bluewhale.sabi")
@IncludeTags("ServiceTest")
public class ServiceTestSuite {
	// This class stays empty. It only holds the annotations above.
}
