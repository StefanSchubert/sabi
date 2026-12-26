/*
 * Copyright (c) 2024 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi;

import org.junit.platform.suite.api.IncludeTags;
import org.junit.platform.suite.api.SelectPackages;
import org.junit.platform.suite.api.Suite;

/**
 * Integration category: cooperation of several real components with real
 * technical dependencies — Spring context, EclipseLink/JPA, transactions and
 * Flyway migrations against a real MariaDB Testcontainer (provisioned by the
 * tests themselves, no externally installed database required).
 *
 * <p>Run with: {@code mvn test -Dtest=IntegrationTestSuite} (Docker required).
 */
@Suite
// Root package: deliberately covers ALL sub-packages (persistence, rest.controller,
// scheduler, services, services.sync, ...). The previous per-package list missed
// de.bluewhale.sabi.services and its sync sub-package, so 12 IntegrationTest-tagged
// classes ran in no suite at all (fixed 2026-12-26). The tag filter keeps the
// categories mutually exclusive, so no class is selected twice.
@SelectPackages("de.bluewhale.sabi")
@IncludeTags("IntegrationTest")
public class IntegrationTestSuite {
	// This class stays empty. It only holds the annotations above.
}
