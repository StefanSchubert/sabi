/*
 * Copyright (c) 2024 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi;

import org.junit.platform.suite.api.IncludeTags;
import org.junit.platform.suite.api.SelectPackages;
import org.junit.platform.suite.api.Suite;

/**
 * Fast-feedback category: pure unit tests without external systems.
 * No Spring context, no database, no Testcontainers, no Docker required —
 * runs in seconds and needs no infrastructure at all.
 *
 * <p>See {@code TEST_ARCHITECTURE.md} in the repository root for the category
 * definitions and how to run this suite: {@code mvn test -Dtest=DeveloperTestSuite}.
 */
@Suite
// Root package: all sabi test code lives below de.bluewhale.sabi, and the tag
// filter selects only the Developer-Test members, so no sub-package needs to
// be listed here (a new package is covered automatically).
@SelectPackages("de.bluewhale.sabi")
@IncludeTags("DeveloperTest")
public class DeveloperTestSuite {
	// This class stays empty. It only holds the annotations above.
}
