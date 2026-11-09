/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.util;

import java.security.SecureRandom;
import java.util.UUID;

/**
 * RFC 9562 UUIDv7 generator for the M0 dual-ID migration (spec 008-native-ios-client).
 *
 * <p>Layout: {@code 48-bit Unix-ms timestamp | version 7 | 12 random bits | variant 10 | 62 random bits}.
 * The timestamp is the leading component, so UUIDv7 values are lexicographically/chronologically
 * ordered — which the sync protocol (M2) relies on for change ordering.
 *
 * <p>New rows created by the server get a UUIDv7 from this generator (via {@code @PrePersist}
 * on the entities). Existing rows were backfilled deterministically by migration V1_9_0_2;
 * both value spaces are valid UUIDv7 and only need to be unique, not formula-compatible.
 *
 * <p>Monotonicity: within one JVM the generator never emits a timestamp smaller than the
 * previous one (guards against clock adjustments and same-millisecond bursts), so ordering
 * of rows created in a tight loop is preserved.
 */
public final class UuidV7 {

    private static final SecureRandom RANDOM = new SecureRandom();
    private static long lastTimestamp = -1L;

    private UuidV7() {
        // utility class
    }

    /**
     * Generates a new UUIDv7 as its canonical 36-character string form.
     */
    public static String generate() {
        long ms = nextMonotonicTimestamp();
        // 48-bit timestamp | 4-bit version (7) | 12 random bits
        long msb = (ms & 0xFFFFFFFFFFFFL) << 16 | 0x7000L | (RANDOM.nextInt(0x1000) & 0xFFFL);
        // variant bits 10 (RFC 4122) | 62 random bits
        long lsb = (RANDOM.nextLong() & 0x3FFFFFFFFFFFFFFFL) | 0x8000000000000000L;
        return new UUID(msb, lsb).toString();
    }

    /**
     * Returns the current Unix time in milliseconds, monotonically increasing per JVM.
     */
    private static long nextMonotonicTimestamp() {
        synchronized (UuidV7.class) {
            long now = System.currentTimeMillis();
            if (now <= lastTimestamp) {
                now = lastTimestamp + 1;
            }
            lastTimestamp = now;
            return now;
        }
    }
}
