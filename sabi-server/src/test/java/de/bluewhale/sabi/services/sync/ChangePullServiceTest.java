/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.services.sync;

import de.bluewhale.sabi.model.sync.SyncChangeTo;
import de.bluewhale.sabi.model.sync.SyncChangesResponseTo;
import de.bluewhale.sabi.model.sync.SyncOp;
import de.bluewhale.sabi.persistence.model.SyncChangeLogEntity;
import de.bluewhale.sabi.persistence.model.UserEntity;
import de.bluewhale.sabi.persistence.repositories.SyncChangeLogRepository;
import de.bluewhale.sabi.persistence.repositories.UserRepository;
import de.bluewhale.sabi.util.TestContainerVersions;
import org.junit.jupiter.api.AfterAll;
import org.junit.jupiter.api.Tag;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.boot.testcontainers.service.connection.ServiceConnection;
import org.springframework.http.HttpStatus;
import org.springframework.test.annotation.DirtiesContext;
import org.springframework.transaction.annotation.Transactional;
import org.testcontainers.containers.MariaDBContainer;
import org.testcontainers.junit.jupiter.Container;
import org.testcontainers.junit.jupiter.Testcontainers;

import java.time.LocalDateTime;
import java.util.ArrayList;
import java.util.List;
import java.util.UUID;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

/**
 * Integration tests for the change-pull service (spec 008-native-ios-client, T038).
 *
 * <p>Pins the contract of {@code GET /api/v1/sync/changes} (contracts/sync-api.md):
 * cursor pagination with a default limit of 500 and a hard cap of 2000
 * (contracts/sync-protocol.md §4), stable ascending {@code seq} order per
 * (user, category), idempotent re-pulls, delete ops without payload (FR-027) and
 * the ownership filter — the user is resolved from the JWT principal, an unknown
 * user is rejected with 403 and cross-user data is never visible (FR-049).
 *
 * <p>Written FIRST: these tests fail until {@code ChangePullService} (T044) exists.
 * Expected service API:
 * <pre>{@code
 * SyncChangesResponseTo pullChanges(String userEmail, String category, long cursor, Integer limit)
 * }</pre>
 * with {@code limit == null} → default 500, {@code limit > 2000} → capped at 2000.
 *
 * @author Stefan Schubert
 */
@SpringBootTest
@Testcontainers
@Tag("IntegrationTest")
@Transactional
@DirtiesContext
public class ChangePullServiceTest implements TestContainerVersions {

    @Container
    @ServiceConnection
    static MariaDBContainer<?> mariaDBContainer = new MariaDBContainer<>(MARIADB_12_2_2).withDatabaseName("sabi");

    @Autowired
    ChangePullService changePullService;

    @Autowired
    UserRepository userRepository;

    @Autowired
    SyncChangeLogRepository changeLogRepository;

    @AfterAll
    static void cleanup() {
        mariaDBContainer.stop();
    }

    // ── helpers ────────────────────────────────────────────────────────────────

    private UserEntity createTestUser(String email) {
        UserEntity user = new UserEntity();
        user.setEmail(email);
        user.setUsername(email.split("@")[0]);
        user.setPassword("");
        user.setValidateToken("");
        user.setValidated(true);
        user.setOidcManaged(true);
        user.setLanguage("de");
        user.setCountry("DE");
        return userRepository.saveAndFlush(user);
    }

    private SyncChangeLogEntity change(UserEntity user, String entityType, String op, int revision) {
        SyncChangeLogEntity entry = new SyncChangeLogEntity();
        entry.setUserId(user.getId());
        entry.setEntityType(entityType);
        entry.setEntityUuid(UUID.randomUUID().toString());
        entry.setOp(op);
        entry.setRevision(revision);
        entry.setPayload("delete".equals(op) ? null : "{\"x\":" + revision + "}");
        entry.setCreatedAt(LocalDateTime.now());
        return changeLogRepository.saveAndFlush(entry);
    }

    private List<SyncChangeLogEntity> bulkChanges(UserEntity user, String entityType, int count) {
        List<SyncChangeLogEntity> entries = new ArrayList<>(count);
        for (int i = 1; i <= count; i++) {
            SyncChangeLogEntity entry = new SyncChangeLogEntity();
            entry.setUserId(user.getId());
            entry.setEntityType(entityType);
            entry.setEntityUuid(UUID.randomUUID().toString());
            entry.setOp("create");
            entry.setRevision(i);
            entry.setPayload("{\"i\":" + i + "}");
            entry.setCreatedAt(LocalDateTime.now());
            entries.add(entry);
        }
        return changeLogRepository.saveAll(entries);
    }

    private List<Long> seqs(SyncChangesResponseTo response) {
        return response.getChanges().stream().map(SyncChangeTo::getSeq).toList();
    }

    // ── ordering & cursor semantics ────────────────────────────────────────────

    @Test
    void pullReturnsChangesSinceCursorInAscendingSeqOrder() {
        UserEntity user = createTestUser("pull-order@example.com");
        // Interleave two categories: the global auto-increment ids are NOT contiguous
        // per category — the pull must order by seq within (user, category).
        SyncChangeLogEntity tank1 = change(user, "tank", "create", 1);
        change(user, "fish", "create", 1);
        SyncChangeLogEntity tank2 = change(user, "tank", "update", 2);
        change(user, "fish", "update", 2);
        SyncChangeLogEntity tank3 = change(user, "tank", "update", 3);

        SyncChangesResponseTo all = changePullService.pullChanges(user.getEmail(), "tank", 0, null);
        assertThat(all.getCategory()).isEqualTo("tank");
        assertThat(seqs(all)).containsExactly(tank1.getId(), tank2.getId(), tank3.getId());
        assertThat(all.getNextCursor()).isEqualTo(tank3.getId());
        assertThat(all.isComplete()).isTrue();

        // Partial pull from a mid-cursor: only changes strictly after the cursor.
        SyncChangesResponseTo tail = changePullService.pullChanges(user.getEmail(), "tank", tank1.getId(), null);
        assertThat(seqs(tail)).containsExactly(tank2.getId(), tank3.getId());
        assertThat(tail.isComplete()).isTrue();

        // Cursor at the last change: nothing left.
        SyncChangesResponseTo none = changePullService.pullChanges(user.getEmail(), "tank", tank3.getId(), null);
        assertThat(none.getChanges()).isEmpty();
        assertThat(none.isComplete()).isTrue();
    }

    @Test
    void pullIsIdempotentForRepeatedRanges() {
        UserEntity user = createTestUser("pull-idem@example.com");
        change(user, "tank", "create", 1);
        change(user, "tank", "update", 2);
        change(user, "tank", "delete", 3);

        List<SyncChangeTo> first = changePullService
                .pullChanges(user.getEmail(), "tank", 0, null).getChanges();
        List<SyncChangeTo> second = changePullService
                .pullChanges(user.getEmail(), "tank", 0, null).getChanges();

        assertThat(second)
                .hasSameSizeAs(first)
                .allSatisfy(c -> {
                    SyncChangeTo same = first.get(first.indexOf(c));
                    assertThat(c.getSeq()).isEqualTo(same.getSeq());
                });
        assertThat(seqsOf(second)).containsExactlyElementsOf(seqsOf(first));
        for (int i = 0; i < first.size(); i++) {
            assertThat(second.get(i).getEntityUuid()).isEqualTo(first.get(i).getEntityUuid());
            assertThat(second.get(i).getOp()).isEqualTo(first.get(i).getOp());
            assertThat(second.get(i).getRevision()).isEqualTo(first.get(i).getRevision());
        }
    }

    private List<Long> seqsOf(List<SyncChangeTo> changes) {
        return changes.stream().map(SyncChangeTo::getSeq).toList();
    }

    @Test
    void pullPaginatesWithExplicitLimit() {
        UserEntity user = createTestUser("pull-page@example.com");
        List<SyncChangeLogEntity> all = bulkChanges(user, "measurement", 5);

        List<Long> pageSeqs = new ArrayList<>();
        long cursor = 0;
        int pages = 0;
        SyncChangesResponseTo page;
        do {
            page = changePullService.pullChanges(user.getEmail(), "measurement", cursor, 2);
            assertThat(page.getCategory()).isEqualTo("measurement");
            pageSeqs.addAll(seqs(page));
            cursor = page.getNextCursor();
            pages++;
        } while (!page.isComplete() && pages < 10);

        // 5 changes, limit 2 → exactly 3 pages: 2 + 2 + 1.
        assertThat(pages).isEqualTo(3);
        // saveAll() returns entities in EclipseLink flush order, not insertion order —
        // the service contract is ascending seq, so sort the expected ids.
        assertThat(pageSeqs)
                .doesNotHaveDuplicates()
                .containsExactlyElementsOf(
                        all.stream().map(SyncChangeLogEntity::getId).sorted().toList());
    }

    @Test
    void pullLimitDefaultsTo500() {
        UserEntity user = createTestUser("pull-default@example.com");
        bulkChanges(user, "measurement", 600);

        SyncChangesResponseTo page = changePullService.pullChanges(user.getEmail(), "measurement", 0, null);
        assertThat(page.getChanges()).hasSize(500);
        assertThat(page.isComplete()).isFalse();
        assertThat(page.getNextCursor()).isEqualTo(page.getChanges().get(499).getSeq());
    }

    @Test
    void pullLimitIsCappedAt2000() {
        UserEntity user = createTestUser("pull-cap@example.com");
        bulkChanges(user, "measurement", 2050);

        SyncChangesResponseTo page = changePullService.pullChanges(user.getEmail(), "measurement", 0, 9999);
        assertThat(page.getChanges()).hasSize(2000);   // capped, not the requested 9999
        assertThat(page.isComplete()).isFalse();

        SyncChangesResponseTo rest = changePullService.pullChanges(
                user.getEmail(), "measurement", page.getNextCursor(), null);
        assertThat(rest.getChanges()).hasSize(50);
        assertThat(rest.isComplete()).isTrue();
    }

    @Test
    void pullOfCategoryWithoutChangesIsEmptyAndComplete() {
        UserEntity user = createTestUser("pull-empty@example.com");

        SyncChangesResponseTo page = changePullService.pullChanges(user.getEmail(), "coral", 0, null);
        assertThat(page.getCategory()).isEqualTo("coral");
        assertThat(page.getChanges()).isEmpty();
        assertThat(page.isComplete()).isTrue();
        assertThat(page.getNextCursor()).isZero();
    }

    @Test
    void deleteChangesCarryNoPayload() {
        UserEntity user = createTestUser("pull-delete@example.com");
        change(user, "fish", "create", 1);
        change(user, "fish", "delete", 2);

        SyncChangesResponseTo page = changePullService.pullChanges(user.getEmail(), "fish", 0, null);
        assertThat(page.getChanges()).hasSize(2);
        assertThat(page.getChanges().get(0).getOp()).isEqualTo(SyncOp.CREATE);
        assertThat(page.getChanges().get(0).getPayload()).isNotNull();
        assertThat(page.getChanges().get(1).getOp()).isEqualTo(SyncOp.DELETE);
        assertThat(page.getChanges().get(1).getPayload()).isNull();   // FR-027
    }

    // ── ownership (FR-049) ─────────────────────────────────────────────────────

    @Test
    void pullForUnknownUserThrows403() {
        // JWT resolves to an email that has no user row (deleted account, stale token).
        assertThatThrownBy(() -> changePullService.pullChanges(
                "ghost-pull@example.com", "tank", 0, null))
                .isInstanceOf(SyncApiException.class)
                .satisfies(ex -> {
                    SyncApiException e = (SyncApiException) ex;
                    assertThat(e.getStatus()).isEqualTo(HttpStatus.FORBIDDEN);
                    assertThat(e.getCode()).isEqualTo("SYNC_UNKNOWN_USER");
                });
    }

    @Test
    void pullIsIsolatedPerUser() {
        UserEntity userA = createTestUser("pull-user-a@example.com");
        UserEntity userB = createTestUser("pull-user-b@example.com");
        change(userA, "tank", "create", 1);
        change(userA, "tank", "update", 2);
        change(userB, "tank", "create", 1);
        change(userB, "fish", "delete", 1);

        SyncChangesResponseTo aTanks = changePullService.pullChanges(userA.getEmail(), "tank", 0, null);
        assertThat(aTanks.getChanges()).hasSize(2);   // B's tank change is invisible to A

        SyncChangesResponseTo aFish = changePullService.pullChanges(userA.getEmail(), "fish", 0, null);
        assertThat(aFish.getChanges()).isEmpty();     // B's fish category is invisible to A
    }

}
