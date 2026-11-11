/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.services.sync;

import de.bluewhale.sabi.persistence.model.SyncDeviceCheckpointEntity;
import de.bluewhale.sabi.persistence.model.SyncDeviceLinkEntity;
import de.bluewhale.sabi.persistence.model.SyncTombstoneEntity;
import de.bluewhale.sabi.persistence.repositories.SyncChangeLogRepository;
import de.bluewhale.sabi.persistence.repositories.SyncDeviceCheckpointRepository;
import de.bluewhale.sabi.persistence.repositories.SyncDeviceLinkRepository;
import de.bluewhale.sabi.persistence.repositories.SyncTombstoneRepository;
import lombok.extern.slf4j.Slf4j;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.scheduling.annotation.Scheduled;
import org.springframework.stereotype.Service;
import org.springframework.transaction.PlatformTransactionManager;
import org.springframework.transaction.support.TransactionTemplate;

import java.time.LocalDateTime;
import java.util.List;

/**
 * Ack-gated tombstone purge (spec 008-native-ios-client, T055, R6/FR-028).
 *
 * <p>A {@code sync_tombstone} row is deleted ONLY when BOTH hold:
 * <ol>
 *   <li>{@code expires_at} has passed ({@code deleted_at + retention}, default 180 days), and</li>
 *   <li>every linked sync device of the owning user has acknowledged past the delete's
 *       change-sequence — i.e. for each device link, a checkpoint row for the tombstone's
 *       category exists with {@code ack_cursor >= deleteSeq}. A device without a checkpoint
 *       row for the category has never pulled it and still needs the tombstone.</li>
 * </ol>
 *
 * <p>A user with NO linked sync devices is purged freely: only sync clients consume the
 * tombstone (the webclient reads the domain tables directly, where the row is already gone).
 * If the delete's change-log row is absent (pruned), the ack gate is satisfied by
 * construction — pruning only happens after every device passed the entry.
 *
 * <p>Runs off-request on a cron (like {@code ReminderScheduler}); each candidate is
 * checked and deleted in its own short transaction, so a long backlog never holds one.
 * Logs are PII-free (FR-051): only user ids, never emails.
 */
@Slf4j
@Service
public class TombstonePurgeService {

    private final SyncTombstoneRepository tombstoneRepository;
    private final SyncChangeLogRepository changeLogRepository;
    private final SyncDeviceLinkRepository deviceLinkRepository;
    private final SyncDeviceCheckpointRepository checkpointRepository;
    private final TransactionTemplate transactionTemplate;

    @Autowired
    public TombstonePurgeService(SyncTombstoneRepository tombstoneRepository,
                                 SyncChangeLogRepository changeLogRepository,
                                 SyncDeviceLinkRepository deviceLinkRepository,
                                 SyncDeviceCheckpointRepository checkpointRepository,
                                 PlatformTransactionManager transactionManager) {
        this.tombstoneRepository = tombstoneRepository;
        this.changeLogRepository = changeLogRepository;
        this.deviceLinkRepository = deviceLinkRepository;
        this.checkpointRepository = checkpointRepository;
        this.transactionTemplate = new TransactionTemplate(transactionManager);
    }

    /**
     * Executes one purge cycle: every expired tombstone whose owning user's devices have
     * all acked past the delete is removed.
     *
     * @return the number of tombstones purged in this cycle
     */
    public int purgeExpired() {
        List<SyncTombstoneEntity> candidates = tombstoneRepository.findByExpiresAtBefore(LocalDateTime.now());
        int purged = 0;
        for (SyncTombstoneEntity candidate : candidates) {
            if (purgeIfFullyAcked(candidate)) {
                purged++;
            }
        }
        if (purged > 0) {
            log.info("Tombstone purge cycle finished, purged={}", purged);
        }
        return purged;
    }

    /** Scheduled entry point (cron configurable, daily 02:30 by default). */
    @Scheduled(cron = "${sabi.sync.tombstone.purge-cron:0 30 2 * * *}")
    public void run() {
        purgeExpired();
    }

    /**
     * Re-checks one candidate inside a short transaction (a concurrent cycle may have
     * purged it already) and deletes it when the ack gate is satisfied.
     */
    private boolean purgeIfFullyAcked(SyncTombstoneEntity candidate) {
        Boolean purged = transactionTemplate.execute(status -> {
            SyncTombstoneEntity tombstone = tombstoneRepository
                    .findByUserIdAndEntityTypeAndEntityUuid(
                            candidate.getUserId(), candidate.getEntityType(), candidate.getEntityUuid())
                    .orElse(null);
            if (tombstone == null || tombstone.getExpiresAt().isAfter(LocalDateTime.now())) {
                return Boolean.FALSE;
            }
            Long deleteSeq = changeLogRepository.findMaxDeleteSeq(
                    tombstone.getUserId(), tombstone.getEntityType(), tombstone.getEntityUuid());
            if (deleteSeq != null && !allDevicesAckedPast(tombstone.getUserId(),
                    tombstone.getEntityType(), deleteSeq)) {
                // At least one linked device has not pulled the delete yet — keep the row.
                return Boolean.FALSE;
            }
            tombstoneRepository.delete(tombstone);
            return Boolean.TRUE;
        });
        return Boolean.TRUE.equals(purged);
    }

    /**
     * True when every linked device of the user has a checkpoint for the category at or
     * past {@code deleteSeq}. No linked devices → true (no sync client can be behind).
     */
    private boolean allDevicesAckedPast(Long userId, String category, Long deleteSeq) {
        List<SyncDeviceLinkEntity> links = deviceLinkRepository.findByUserId(userId);
        if (links.isEmpty()) {
            return true;
        }
        for (SyncDeviceLinkEntity link : links) {
            SyncDeviceCheckpointEntity checkpoint = checkpointRepository
                    .findByUserIdAndDeviceIdAndCategory(userId, link.getDeviceId(), category)
                    .orElse(null);
            if (checkpoint == null || checkpoint.getAckCursor() < deleteSeq) {
                return false;
            }
        }
        return true;
    }

}
