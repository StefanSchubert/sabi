/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.services.sync;

import de.bluewhale.sabi.persistence.repositories.SyncChangeLogRepository;
import io.micrometer.core.instrument.Counter;
import io.micrometer.core.instrument.Gauge;
import io.micrometer.core.instrument.MeterRegistry;
import io.micrometer.core.instrument.Timer;
import org.springframework.stereotype.Component;

import java.util.HashMap;
import java.util.Map;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.atomic.AtomicLong;

/**
 * Micrometer metrics of the sync service (spec 008-native-ios-client, T018, FR-057).
 * All metric names are prefixed {@code sabi_sync_}; tag values are low-cardinality
 * (outcome, problem code, category) — no PII in metric names or tags (FR-051).
 *
 * <ul>
 *   <li>{@code sabi_sync_session_duration} — Timer, tag {@code outcome}
 *       ({@code success} or the problem code of a failed session)</li>
 *   <li>{@code sabi_sync_session_failures} — Counter, tag {@code code} (problem code)</li>
 *   <li>{@code sabi_sync_status_duration} — Timer, tag {@code outcome}
 *       (GET /api/v1/sync/status, T064)</li>
 *   <li>{@code sabi_sync_ack_duration} — Timer, tag {@code outcome}
 *       (POST /api/v1/sync/ack, T064)</li>
 *   <li>{@code sabi_sync_pending_backlog} — Gauge, tag {@code category}: remote changes
 *       not yet acked by ANY device of the owning user (drives pruning visibility)</li>
 * </ul>
 */
@Component
public class SyncMetrics {

    private final MeterRegistry registry;

    private final SyncChangeLogRepository changeLogRepository;

    /** Live gauge values per category; gauges are registered lazily on first sight. */
    private final Map<String, AtomicLong> pendingByCategory = new ConcurrentHashMap<>();

    public SyncMetrics(MeterRegistry registry, SyncChangeLogRepository changeLogRepository) {
        this.registry = registry;
        this.changeLogRepository = changeLogRepository;
    }

    /** Starts a duration sample for a sync session (stop via {@link #stopSessionTimer}). */
    public Timer.Sample startSample() {
        return Timer.start(registry);
    }

    /** Stops the session duration timer; {@code outcome} is {@code success} or a problem code. */
    public void stopSessionTimer(Timer.Sample sample, String outcome) {
        sample.stop(Timer.builder("sabi_sync_session_duration")
                .tag("outcome", outcome)
                .description("Duration of POST /api/v1/sync/session by outcome")
                .register(registry));
    }

    /** Stops the status duration timer; {@code outcome} is {@code success} or a problem code. */
    public void stopStatusTimer(Timer.Sample sample, String outcome) {
        sample.stop(Timer.builder("sabi_sync_status_duration")
                .tag("outcome", outcome)
                .description("Duration of GET /api/v1/sync/status by outcome")
                .register(registry));
    }

    /** Stops the ack duration timer; {@code outcome} is {@code success} or a problem code. */
    public void stopAckTimer(Timer.Sample sample, String outcome) {
        sample.stop(Timer.builder("sabi_sync_ack_duration")
                .tag("outcome", outcome)
                .description("Duration of POST /api/v1/sync/ack by outcome")
                .register(registry));
    }

    /** Counts a failed sync session by its machine-readable problem code. */
    public void recordSessionFailure(String code) {
        Counter.builder("sabi_sync_session_failures")
                .tag("code", code)
                .description("Failed sync sessions by problem code")
                .register(registry)
                .increment();
    }

    /**
     * Refreshes the per-category pending backlog gauges from the change log. Called on
     * every successful session start (the only M0 sync operation): one aggregate query
     * per session, cheap at the expected session frequency. Categories that no longer
     * have pending changes (pruned) drop to 0.
     */
    public void refreshBacklog() {
        Map<String, Long> current = new HashMap<>();
        for (Object[] row : changeLogRepository.findTotalPendingPerEntityType()) {
            current.put((String) row[0], (Long) row[1]);
        }
        for (Map.Entry<String, Long> entry : current.entrySet()) {
            pendingByCategory.computeIfAbsent(entry.getKey(), category -> {
                AtomicLong value = new AtomicLong(0);
                Gauge.builder("sabi_sync_pending_backlog", value, Number::longValue)
                        .tag("category", category)
                        .description("Remote changes not yet acked by any device of the owning user")
                        .register(registry);
                return value;
            }).set(entry.getValue());
        }
        for (Map.Entry<String, AtomicLong> entry : pendingByCategory.entrySet()) {
            if (!current.containsKey(entry.getKey())) {
                entry.getValue().set(0);
            }
        }
    }

}
