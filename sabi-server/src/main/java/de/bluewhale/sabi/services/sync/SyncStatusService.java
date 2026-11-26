/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.services.sync;

import de.bluewhale.sabi.model.sync.SyncStatusResponseTo;
import de.bluewhale.sabi.persistence.model.SyncDeviceCheckpointEntity;
import de.bluewhale.sabi.persistence.model.SyncDeviceLinkEntity;
import de.bluewhale.sabi.persistence.model.UserEntity;
import de.bluewhale.sabi.persistence.repositories.SyncChangeLogRepository;
import de.bluewhale.sabi.persistence.repositories.SyncDeviceCheckpointRepository;
import de.bluewhale.sabi.persistence.repositories.SyncDeviceLinkRepository;
import de.bluewhale.sabi.persistence.repositories.UserRepository;
import io.micrometer.core.instrument.Timer;
import lombok.extern.slf4j.Slf4j;
import org.springframework.http.HttpStatus;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Transactional;

import java.time.Instant;
import java.time.ZoneId;
import java.util.Comparator;
import java.util.HashMap;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Optional;

/**
 * Server-side facts of the sync status surface (spec 008-native-ios-client, T064,
 * FR-038/FR-039). Reports what the server knows — deliberately NOT reachability,
 * which is a separate client-side fact (FR-039: the two must never be conflated):
 *
 * <ul>
 *   <li>{@code lastSuccessfulSync} — MAX of {@code last_successful_sync} across the
 *       user's device links (stamped by the push service on rounds that applied at
 *       least one change; US5 AS3: a failed run is not a successful sync)</li>
 *   <li>{@code remotePendingPerCategory} — change-log rows beyond the MIN ack cursor
 *       across ALL of the user's devices (a single device behind keeps its changes
 *       pending for the others); categories without any change are omitted</li>
 *   <li>{@code openConflicts} — client-reported (data-model.md: no server-side
 *       conflict table) and echoed</li>
 *   <li>{@code protocolVersion} — max negotiated version across the user's linked
 *       devices, fallback to the server's max supported version (sync-protocol.md §2)</li>
 * </ul>
 *
 * <p>Security (FR-049): the acting user is always resolved from the JWT principal
 * (email); all queries are filtered by the resolved user id. Logs are PII-free
 * (FR-051): only {@code user_id}, never emails or names.
 */
@Slf4j
@Service
public class SyncStatusService {

    private final UserRepository userRepository;

    private final SyncChangeLogRepository changeLogRepository;

    private final SyncDeviceLinkRepository deviceLinkRepository;

    private final SyncDeviceCheckpointRepository checkpointRepository;

    private final SyncMetrics syncMetrics;

    public SyncStatusService(UserRepository userRepository,
                             SyncChangeLogRepository changeLogRepository,
                             SyncDeviceLinkRepository deviceLinkRepository,
                             SyncDeviceCheckpointRepository checkpointRepository,
                             SyncMetrics syncMetrics) {
        this.userRepository = userRepository;
        this.changeLogRepository = changeLogRepository;
        this.deviceLinkRepository = deviceLinkRepository;
        this.checkpointRepository = checkpointRepository;
        this.syncMetrics = syncMetrics;
    }

    /**
     * Reports the server-side sync facts for the acting user.
     *
     * @param userEmail     the JWT principal (email) — never a value from the request
     * @param openConflicts client-reported count of unresolved conflicts (echoed)
     * @throws SyncApiException 403 when the user cannot be resolved (SYNC_UNKNOWN_USER)
     */
    @Transactional(readOnly = true)
    public SyncStatusResponseTo status(String userEmail, long openConflicts) {
        Timer.Sample sample = syncMetrics.startSample();
        String outcome = "success";
        try {
            return doStatus(userEmail, openConflicts);
        } catch (SyncApiException e) {
            outcome = e.getCode();
            throw e;
        } finally {
            syncMetrics.stopStatusTimer(sample, outcome);
        }
    }

    private SyncStatusResponseTo doStatus(String userEmail, long openConflicts) {
        UserEntity user = userRepository.getByEmail(userEmail);
        if (user == null) {
            // User reference omitted: the entity is not resolved, and emails are PII (FR-051).
            log.warn("Rejected sync status request: authenticated user not found in database");
            throw new SyncApiException(HttpStatus.FORBIDDEN, "SYNC_UNKNOWN_USER",
                    "Authenticated user could not be resolved");
        }

        List<SyncDeviceLinkEntity> links = deviceLinkRepository.findByUserId(user.getId());

        SyncStatusResponseTo response = new SyncStatusResponseTo();
        response.setProtocolVersion(maxProtocolVersion(links));
        response.setLastSuccessfulSync(maxLastSuccessfulSync(links));
        response.setRemotePendingPerCategory(remotePendingPerCategory(user.getId(), links));
        response.setOpenConflicts(openConflicts);

        log.info("Sync status reported: user_id={} devices={} open_conflicts={}",
                user.getId(), links.size(), openConflicts);
        return response;
    }

    /**
     * MAX of the devices' {@code last_successful_sync} stamps (the server's default
     * zone converts to the wire Instant); {@code null} when no device synced yet.
     */
    private static Instant maxLastSuccessfulSync(List<SyncDeviceLinkEntity> links) {
        Instant max = null;
        for (SyncDeviceLinkEntity link : links) {
            if (link.getLastSuccessfulSync() == null) {
                continue;
            }
            Instant instant = link.getLastSuccessfulSync().atZone(ZoneId.systemDefault()).toInstant();
            if (max == null || instant.isAfter(max)) {
                max = instant;
            }
        }
        return max;
    }

    /**
     * Highest negotiated protocol version across the user's linked devices; fallback
     * to the server's max supported version when no device is linked yet (or none
     * recorded a version).
     */
    private static String maxProtocolVersion(List<SyncDeviceLinkEntity> links) {
        ProtocolVersion best = null;
        for (SyncDeviceLinkEntity link : links) {
            Optional<ProtocolVersion> parsed = ProtocolVersion.parse(link.getProtocolVersion());
            if (parsed.isPresent() && (best == null || parsed.get().compareTo(best) > 0)) {
                best = parsed.get();
            }
        }
        if (best == null) {
            return SyncSessionService.SUPPORTED_PROTOCOL_VERSIONS.stream()
                    .max(Comparator.naturalOrder())
                    .map(ProtocolVersion::toString)
                    .orElse("1.0");
        }
        return best.toString();
    }

    /**
     * Per-category remote backlog for the user as a whole: change-log rows beyond the
     * MIN ack cursor across ALL of the user's linked devices. A linked device without a
     * checkpoint row for a category contributes 0 (it has never pulled that category),
     * so a single device behind keeps its changes pending for the others. With no
     * linked device at all, nothing has been acked by anyone — cursor 0. Categories
     * without any change are omitted (the client treats absence as "no remote changes").
     */
    private Map<String, Long> remotePendingPerCategory(Long userId, List<SyncDeviceLinkEntity> links) {
        // deviceId -> category -> ack cursor (sparse: only ever-acked categories).
        Map<String, Map<String, Long>> cursorByDevice = new HashMap<>();
        for (SyncDeviceCheckpointEntity checkpoint : checkpointRepository.findByUserId(userId)) {
            cursorByDevice.computeIfAbsent(checkpoint.getDeviceId(), key -> new HashMap<>())
                    .put(checkpoint.getCategory(),
                            checkpoint.getAckCursor() == null ? 0L : checkpoint.getAckCursor());
        }

        Map<String, Long> pending = new LinkedHashMap<>();
        for (Object[] row : changeLogRepository.findMaxIdPerEntityType(userId)) {
            String category = (String) row[0];
            long minCursor = links.isEmpty() ? 0L : Long.MAX_VALUE;
            for (SyncDeviceLinkEntity link : links) {
                Long cursor = cursorByDevice.getOrDefault(link.getDeviceId(), Map.of()).get(category);
                long deviceCursor = cursor == null ? 0L : cursor;
                if (deviceCursor < minCursor) {
                    minCursor = deviceCursor;
                }
            }
            pending.put(category,
                    changeLogRepository.countByUserIdAndEntityTypeAndIdGreaterThan(userId, category, minCursor));
        }
        return pending;
    }

}
