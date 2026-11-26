/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.services.sync;

import de.bluewhale.sabi.model.sync.SyncCategoryStatusTo;
import de.bluewhale.sabi.model.sync.SyncSessionRequestTo;
import de.bluewhale.sabi.model.sync.SyncSessionResponseTo;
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
import java.time.LocalDateTime;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Optional;

/**
 * Starts and negotiates sync sessions (spec 008-native-ios-client, T016).
 *
 * <p>Security (FR-049): the acting user is always resolved from the JWT principal
 * (email), never from the request payload. All queries are filtered by the resolved
 * user id. Logs are PII-free (FR-051): only {@code user_id} and the client-generated
 * device id, never emails or names.
 */
@Slf4j
@Service
public class SyncSessionService {

    /**
     * Protocol versions this server implements (sync-protocol.md §2). A minor bump may
     * add optional fields/endpoints; a major bump is required for incompatible changes.
     */
    static final List<ProtocolVersion> SUPPORTED_PROTOCOL_VERSIONS = List.of(new ProtocolVersion(1, 0));

    private final UserRepository userRepository;

    private final SyncChangeLogRepository changeLogRepository;

    private final SyncDeviceLinkRepository deviceLinkRepository;

    private final SyncDeviceCheckpointRepository checkpointRepository;

    private final SyncMetrics syncMetrics;

    private final ChangeLogBackfillService backfillService;

    public SyncSessionService(UserRepository userRepository,
                              SyncChangeLogRepository changeLogRepository,
                              SyncDeviceLinkRepository deviceLinkRepository,
                              SyncDeviceCheckpointRepository checkpointRepository,
                              SyncMetrics syncMetrics,
                              ChangeLogBackfillService backfillService) {
        this.userRepository = userRepository;
        this.changeLogRepository = changeLogRepository;
        this.deviceLinkRepository = deviceLinkRepository;
        this.checkpointRepository = checkpointRepository;
        this.syncMetrics = syncMetrics;
        this.backfillService = backfillService;
    }

    /**
     * Negotiates the protocol version (highest mutually supported, sync-protocol.md §2)
     * and returns the server's view of this device's state: per-category server cursors
     * (MAX change-log id) and backlog (changes not yet pulled by this device).
     *
     * <p>The device link is upserted on every session (last negotiated version + last-seen).
     * Categories without any change are omitted from the response.
     *
     * <p>Metrics (T018, FR-057): duration timer {@code sabi_sync_session_duration}
     * (outcome tag), failure counter {@code sabi_sync_session_failures} (code tag) and
     * the per-category backlog gauge refresh.
     *
     * @param userEmail the JWT principal (email) — never a value from the request body
     * @param request   device id + client-supported protocol versions
     * @throws SyncApiException 403 when the user cannot be resolved, 426
     *                          {@code SYNC_VERSION_MISMATCH} when no version is common
     */
    @Transactional
    public SyncSessionResponseTo startSession(String userEmail, SyncSessionRequestTo request) {
        Timer.Sample sample = syncMetrics.startSample();
        String outcome = "success";
        try {
            return doStartSession(userEmail, request);
        } catch (SyncApiException e) {
            outcome = e.getCode();
            syncMetrics.recordSessionFailure(e.getCode());
            throw e;
        } finally {
            syncMetrics.stopSessionTimer(sample, outcome);
        }
    }

    private SyncSessionResponseTo doStartSession(String userEmail, SyncSessionRequestTo request) {
        UserEntity user = userRepository.getByEmail(userEmail);
        if (user == null) {
            // User reference omitted: the entity is not resolved, and emails are PII (FR-051).
            log.warn("Rejected sync session: authenticated user not found in database");
            throw new SyncApiException(HttpStatus.FORBIDDEN, "SYNC_UNKNOWN_USER",
                    "Authenticated user could not be resolved");
        }

        ProtocolVersion negotiated = negotiate(request.getSupportedProtocolVersions());
        upsertDeviceLink(user.getId(), request.getDeviceId(), negotiated);

        // Legacy-state backfill (T097): domain rows without change-log coverage get an
        // op=create entry before the cursors/backlog are computed, so this session already
        // sees them. Joins this transaction; idempotent (0 on subsequent sessions).
        backfillService.backfillForUser(user);

        Map<String, Long> backlog = new LinkedHashMap<>();
        SyncSessionResponseTo response = new SyncSessionResponseTo();
        response.setNegotiatedProtocolVersion(negotiated.toString());
        response.setServerTime(Instant.now());
        response.setCategories(buildCategoryStatus(user.getId(), request.getDeviceId(), backlog));
        response.setBacklogPerCategory(backlog);

        syncMetrics.refreshBacklog();

        log.info("Sync session started: user_id={} device_id={} protocol_version={}",
                user.getId(), request.getDeviceId(), negotiated);
        return response;
    }

    /**
     * Selects the highest mutually supported protocol version. Malformed client versions
     * are ignored (sync-protocol.md §2: major.minor). No common version → 426
     * {@code SYNC_VERSION_MISMATCH}: the client must stop synchronizing and show an
     * "app update required" message (no partial application, no data corruption).
     */
    private ProtocolVersion negotiate(List<String> clientVersions) {
        ProtocolVersion best = null;
        if (clientVersions != null) {
            for (String raw : clientVersions) {
                Optional<ProtocolVersion> parsed = ProtocolVersion.parse(raw);
                if (parsed.isPresent() && SUPPORTED_PROTOCOL_VERSIONS.contains(parsed.get())) {
                    ProtocolVersion version = parsed.get();
                    if (best == null || version.compareTo(best) > 0) {
                        best = version;
                    }
                }
            }
        }
        if (best == null) {
            throw new SyncApiException(HttpStatus.UPGRADE_REQUIRED, "SYNC_VERSION_MISMATCH",
                    "No common sync protocol version; the client must update its app");
        }
        return best;
    }

    /** Creates or refreshes the device link row (upsert on the composite PK). */
    private void upsertDeviceLink(Long userId, String deviceId, ProtocolVersion negotiated) {
        LocalDateTime now = LocalDateTime.now();
        SyncDeviceLinkEntity link = deviceLinkRepository.findByUserIdAndDeviceId(userId, deviceId)
                .orElseGet(() -> {
                    SyncDeviceLinkEntity fresh = new SyncDeviceLinkEntity();
                    fresh.setUserId(userId);
                    fresh.setDeviceId(deviceId);
                    return fresh;
                });
        link.setProtocolVersion(negotiated.toString());
        link.setLastSeenAt(now);
        deviceLinkRepository.save(link);
    }

    /**
     * Per-category server cursors + backlog for one device. The backlog counts changes
     * beyond the device's ack cursor (0 when the category was never acked). Categories
     * without changes are omitted. Fills {@code backlog} as a side channel for the
     * response's {@code backlogPerCategory} map.
     */
    private List<SyncCategoryStatusTo> buildCategoryStatus(Long userId, String deviceId, Map<String, Long> backlog) {
        List<SyncCategoryStatusTo> categories = new ArrayList<>();
        for (Object[] row : changeLogRepository.findMaxIdPerEntityType(userId)) {
            String category = (String) row[0];
            long serverCursor = (Long) row[1];
            long ackCursor = checkpointRepository.findByUserIdAndDeviceIdAndCategory(userId, deviceId, category)
                    .map(SyncDeviceCheckpointEntity::getAckCursor)
                    .orElse(0L);
            long pending = changeLogRepository.countByUserIdAndEntityTypeAndIdGreaterThan(userId, category, ackCursor);

            SyncCategoryStatusTo status = new SyncCategoryStatusTo();
            status.setCategory(category);
            status.setServerCursor(serverCursor);
            status.setPendingRemoteChanges(pending);
            categories.add(status);
            backlog.put(category, pending);
        }
        return categories;
    }

}

/**
 * Sync protocol version (major.minor, sync-protocol.md §2). Comparable by major then
 * minor; {@code toString()} yields the wire format (e.g. {@code 1.0}). Package-visible
 * so the status service can compare the versions recorded on device links (T064).
 */
record ProtocolVersion(int major, int minor) implements Comparable<ProtocolVersion> {

    /** Parses a {@code major.minor} version string; malformed input yields empty. */
    static Optional<ProtocolVersion> parse(String raw) {
        if (raw == null) {
            return Optional.empty();
        }
        String[] parts = raw.trim().split("\\.");
        if (parts.length != 2) {
            return Optional.empty();
        }
        try {
            int major = Integer.parseInt(parts[0].trim());
            int minor = Integer.parseInt(parts[1].trim());
            if (major < 0 || minor < 0) {
                return Optional.empty();
            }
            return Optional.of(new ProtocolVersion(major, minor));
        } catch (NumberFormatException e) {
            return Optional.empty();
        }
    }

    @Override
    public int compareTo(ProtocolVersion other) {
        int byMajor = Integer.compare(major, other.major);
        return byMajor != 0 ? byMajor : Integer.compare(minor, other.minor);
    }

    @Override
    public String toString() {
        return major + "." + minor;
    }

}
