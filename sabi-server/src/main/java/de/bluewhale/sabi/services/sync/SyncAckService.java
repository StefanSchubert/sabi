/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.services.sync;

import de.bluewhale.sabi.model.sync.SyncAckRequestTo;
import de.bluewhale.sabi.model.sync.SyncAckResponseTo;
import de.bluewhale.sabi.persistence.model.SyncDeviceCheckpointEntity;
import de.bluewhale.sabi.persistence.model.UserEntity;
import de.bluewhale.sabi.persistence.repositories.SyncDeviceCheckpointRepository;
import de.bluewhale.sabi.persistence.repositories.SyncDeviceLinkRepository;
import de.bluewhale.sabi.persistence.repositories.UserRepository;
import io.micrometer.core.instrument.Timer;
import lombok.extern.slf4j.Slf4j;
import org.springframework.http.HttpStatus;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Transactional;

import java.time.LocalDateTime;
import java.util.Map;

/**
 * Server side of the sync ack API (spec 008-native-ios-client, T064, R6): advances
 * the server-side knowledge of ONE device's pull position. A checkpoint row per
 * category is upserted with {@code GREATEST(existing, new)} — the cursor only moves
 * forward, so a stale or re-sent ack is a natural no-op (idempotent without an
 * idempotency header). This drives change-log pruning and the tombstone ack-gated
 * purge (R6).
 *
 * <p>Security (FR-049): the acting user is always resolved from the JWT principal
 * (email); the device must be linked to THAT user (the link lookup is filtered by
 * the resolved user id — cross-user acks are structurally impossible). Logs are
 * PII-free (FR-051): only {@code user_id} and the client-generated device id.
 */
@Slf4j
@Service
public class SyncAckService {

    private final UserRepository userRepository;

    private final SyncDeviceLinkRepository deviceLinkRepository;

    private final SyncDeviceCheckpointRepository checkpointRepository;

    private final SyncMetrics syncMetrics;

    public SyncAckService(UserRepository userRepository,
                          SyncDeviceLinkRepository deviceLinkRepository,
                          SyncDeviceCheckpointRepository checkpointRepository,
                          SyncMetrics syncMetrics) {
        this.userRepository = userRepository;
        this.deviceLinkRepository = deviceLinkRepository;
        this.checkpointRepository = checkpointRepository;
        this.syncMetrics = syncMetrics;
    }

    /**
     * Acknowledges the device's per-category pull positions.
     *
     * @param userEmail the JWT principal (email) — never a value from the request body
     * @param request   device id + per-category cursors (last acknowledged change-log ids)
     * @throws SyncApiException 403 {@code SYNC_UNKNOWN_USER} when the principal is not a
     *                          user, 403 {@code SYNC_UNKNOWN_DEVICE} when the device is not
     *                          linked to this account (no checkpoint rows are created then)
     */
    @Transactional
    public SyncAckResponseTo ack(String userEmail, SyncAckRequestTo request) {
        Timer.Sample sample = syncMetrics.startSample();
        String outcome = "success";
        try {
            return doAck(userEmail, request);
        } catch (SyncApiException e) {
            outcome = e.getCode();
            throw e;
        } finally {
            syncMetrics.stopAckTimer(sample, outcome);
        }
    }

    private SyncAckResponseTo doAck(String userEmail, SyncAckRequestTo request) {
        UserEntity user = userRepository.getByEmail(userEmail);
        if (user == null) {
            // User reference omitted: the entity is not resolved, and emails are PII (FR-051).
            log.warn("Rejected sync ack: authenticated user not found in database");
            throw new SyncApiException(HttpStatus.FORBIDDEN, "SYNC_UNKNOWN_USER",
                    "Authenticated user could not be resolved");
        }
        if (deviceLinkRepository.findByUserIdAndDeviceId(user.getId(), request.getDeviceId()).isEmpty()) {
            // PII-free: the device id is client-generated and safe to log (FR-051).
            log.warn("Rejected sync ack: unknown device_id={} for user_id={}",
                    request.getDeviceId(), user.getId());
            throw new SyncApiException(HttpStatus.FORBIDDEN, "SYNC_UNKNOWN_DEVICE",
                    "Device is not linked to this account");
        }

        LocalDateTime now = LocalDateTime.now();
        for (Map.Entry<String, Long> entry : request.getCategories().entrySet()) {
            upsertCheckpoint(user.getId(), request.getDeviceId(), entry.getKey(), entry.getValue(), now);
        }

        log.info("Sync ack processed: user_id={} device_id={} categories={}",
                user.getId(), request.getDeviceId(), request.getCategories().size());

        SyncAckResponseTo response = new SyncAckResponseTo();
        response.setAcknowledged(true);
        return response;
    }

    /**
     * Upserts the (user, device, category) checkpoint with GREATEST(existing, new):
     * the cursor only moves forward (R6), so a stale ack from a slow device is a
     * no-op and re-sending the same position is idempotent.
     */
    private void upsertCheckpoint(Long userId, String deviceId, String category, long cursor, LocalDateTime now) {
        SyncDeviceCheckpointEntity checkpoint = checkpointRepository
                .findByUserIdAndDeviceIdAndCategory(userId, deviceId, category)
                .orElseGet(() -> {
                    SyncDeviceCheckpointEntity fresh = new SyncDeviceCheckpointEntity();
                    fresh.setUserId(userId);
                    fresh.setDeviceId(deviceId);
                    fresh.setCategory(category);
                    return fresh;
                });
        long existing = checkpoint.getAckCursor() == null ? 0L : checkpoint.getAckCursor();
        checkpoint.setAckCursor(Math.max(existing, cursor));
        checkpoint.setUpdatedAt(now);
        checkpointRepository.save(checkpoint);
    }

}
