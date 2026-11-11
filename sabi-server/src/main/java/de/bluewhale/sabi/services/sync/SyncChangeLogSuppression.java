/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.services.sync;

import org.springframework.stereotype.Component;

/**
 * Thread-local suppression flag for the domain-write change-log observer (T096).
 *
 * <p>When the sync push path materializes an accepted change into a domain table
 * ({@link SyncDomainApplier}), the central JPA lifecycle observer must NOT record a
 * second {@code sync_change_log} entry — the push itself already recorded the change
 * and returns its sequence to the client. The applier sets this flag around its
 * domain writes (and flushes within that window so lifecycle callbacks fire while it
 * is active); the observer checks {@link #isSuppressed()} before recording.
 *
 * <p>Thread-local because JPA lifecycle callbacks run on the thread that performs the
 * write, which is the same thread that processes the push batch.
 */
@Component
public class SyncChangeLogSuppression {

    private static final ThreadLocal<Boolean> SUPPRESSED = new ThreadLocal<>();

    /** Marks the current thread as materializing sync pushes — observer stays silent. */
    public void suppress() {
        SUPPRESSED.set(Boolean.TRUE);
    }

    /** Clears the flag (always call in a {@code finally} block). */
    public void clear() {
        SUPPRESSED.remove();
    }

    /** Whether domain writes on the current thread must not be recorded in the change log. */
    public boolean isSuppressed() {
        return Boolean.TRUE.equals(SUPPRESSED.get());
    }

}
