/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.services.sync;

import de.bluewhale.sabi.model.sync.SyncMergeCandidateTo;
import de.bluewhale.sabi.model.sync.SyncMergeCandidatesRequestTo;
import de.bluewhale.sabi.model.sync.SyncMergeCandidatesResponseTo;
import de.bluewhale.sabi.model.sync.SyncMergeDecision;
import de.bluewhale.sabi.model.sync.SyncMergeResolutionResultTo;
import de.bluewhale.sabi.model.sync.SyncMergeResolutionTo;
import de.bluewhale.sabi.model.sync.SyncMergeResolveRequestTo;
import de.bluewhale.sabi.model.sync.SyncMergeResolveResponseTo;
import de.bluewhale.sabi.model.sync.SyncOp;
import de.bluewhale.sabi.persistence.model.AquariumEntity;
import de.bluewhale.sabi.persistence.model.SyncChangeLogEntity;
import de.bluewhale.sabi.persistence.model.SyncDeviceLinkEntity;
import de.bluewhale.sabi.persistence.model.SyncTombstoneEntity;
import de.bluewhale.sabi.persistence.model.UserEntity;
import de.bluewhale.sabi.persistence.repositories.AquariumRepository;
import de.bluewhale.sabi.persistence.repositories.SyncChangeLogRepository;
import de.bluewhale.sabi.persistence.repositories.SyncDeviceLinkRepository;
import de.bluewhale.sabi.persistence.repositories.SyncTombstoneRepository;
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
import org.springframework.transaction.PlatformTransactionManager;
import org.springframework.transaction.annotation.Transactional;
import org.springframework.transaction.support.TransactionTemplate;
import org.testcontainers.containers.MariaDBContainer;
import org.testcontainers.junit.jupiter.Container;
import org.testcontainers.junit.jupiter.Testcontainers;
import tools.jackson.databind.JsonNode;
import tools.jackson.databind.json.JsonMapper;

import java.time.LocalDateTime;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Map;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

/**
 * Integration tests for the account-linking merge service (spec 008-native-ios-client,
 * T068 / US4). The service detects suspected duplicates among the user's LIVE entities
 * (detection only — FR-034/FR-035: the server never merges automatically) and applies
 * the user's explicit decisions on confirm:
 *
 * <ul>
 *   <li>{@code keep_local} — the server-side copy becomes a tombstone (delete change +
 *       {@code sync_tombstone} row + domain projection removed);</li>
 *   <li>{@code keep_remote} — the local-side copy becomes a tombstone;</li>
 *   <li>{@code keep_both} — no-op, both records stay live (C1 additive semantics);</li>
 *   <li>{@code merge_fields} — the surviving record (the local UUID, one stable identity
 *       on both clients, US4 AS4) receives an update change with the field-level merge
 *       (field → {@code local}/{@code remote} side selector; unlisted fields keep the
 *       local value), and the server copy is tombstoned.</li>
 * </ul>
 *
 * <p>Multi-tenancy (FR-049): the acting user is always the JWT principal; every lookup
 * is filtered by the resolved user id. The acting device's link row is upserted on first
 * contact (the merge review IS the linking flow, T086–T091) — only a missing/blank
 * {@code deviceId} is 403 {@code SYNC_UNKNOWN_DEVICE}. Logs and details are PII-free (FR-051).
 *
 * @author Stefan Schubert
 */
@SpringBootTest
@Testcontainers
@Tag("IntegrationTest")
@Transactional
@DirtiesContext
public class MergeServiceTest implements TestContainerVersions {

    private static final JsonMapper JSON = new JsonMapper();

    /** Deterministic 36-char UUIDv7-style identities for the test fixtures. */
    private static final String TANK_SERVER = "01920000-0000-7000-8000-0000000000a1";
    private static final String TANK_LOCAL = "01920000-0000-7000-8000-0000000000a2";
    private static final String TANK_OTHER = "01920000-0000-7000-8000-0000000000a3";
    private static final String FISH_SERVER = "01920000-0000-7000-8000-0000000000b1";
    private static final String FISH_LOCAL = "01920000-0000-7000-8000-0000000000b2";
    private static final String MEAS_SERVER = "01920000-0000-7000-8000-0000000000c1";
    private static final String MEAS_LOCAL = "01920000-0000-7000-8000-0000000000c2";
    private static final String PARAM_REF = "01920000-0000-7000-8000-0000000000d1";

    @Container
    @ServiceConnection
    static MariaDBContainer<?> mariaDBContainer = new MariaDBContainer<>(MARIADB_12_2_2).withDatabaseName("sabi");

    @Autowired
    MergeService mergeService;

    @Autowired
    UserRepository userRepository;

    @Autowired
    SyncDeviceLinkRepository deviceLinkRepository;

    @Autowired
    SyncChangeLogRepository changeLogRepository;

    @Autowired
    SyncTombstoneRepository tombstoneRepository;

    @Autowired
    ChangeLogWriter changeLogWriter;

    @Autowired
    AquariumRepository aquariumRepository;

    @Autowired
    PlatformTransactionManager transactionManager;

    /** Independent of this test's transaction — commits, so the post-commit observer drain runs. */
    private TransactionTemplate independentTx() {
        TransactionTemplate template = new TransactionTemplate(transactionManager);
        template.setPropagationBehavior(TransactionTemplate.PROPAGATION_REQUIRES_NEW);
        return template;
    }

    @AfterAll
    static void cleanup() {
        mariaDBContainer.stop();
    }

    // ── fixtures ───────────────────────────────────────────────────────────────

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

    private void link(Long userId, String deviceId) {
        SyncDeviceLinkEntity link = new SyncDeviceLinkEntity();
        link.setUserId(userId);
        link.setDeviceId(deviceId);
        link.setProtocolVersion("1.0");
        link.setLastSeenAt(LocalDateTime.now());
        deviceLinkRepository.saveAndFlush(link);
    }

    /** Records a create change (revision 1) through the real write funnel. */
    private long recordCreate(UserEntity user, String category, String uuid, String payloadJson) {
        return changeLogWriter.recordChange(user, category, uuid, SyncOp.CREATE, 1, payloadJson);
    }

    /** Records an update change at the next revision of the entity. */
    private long recordUpdate(UserEntity user, String category, String uuid, String payloadJson) {
        int next = changeLogRepository.findMaxRevision(user.getId(), category, uuid) + 1;
        return changeLogWriter.recordChange(user, category, uuid, SyncOp.UPDATE, next, payloadJson);
    }

    /** Tombstones the entity: delete change at the next revision + sync_tombstone row. */
    private void tombstone(UserEntity user, String category, String uuid) {
        int next = changeLogRepository.findMaxRevision(user.getId(), category, uuid) + 1;
        changeLogWriter.recordChange(user, category, uuid, SyncOp.DELETE, next, null);
        SyncTombstoneEntity tombstone = new SyncTombstoneEntity();
        tombstone.setUserId(user.getId());
        tombstone.setEntityType(category);
        tombstone.setEntityUuid(uuid);
        LocalDateTime now = LocalDateTime.now();
        tombstone.setDeletedAt(now);
        tombstone.setExpiresAt(now.plusDays(180));
        tombstoneRepository.saveAndFlush(tombstone);
    }

    private SyncMergeCandidatesRequestTo candidatesRequest(String deviceId) {
        SyncMergeCandidatesRequestTo request = new SyncMergeCandidatesRequestTo();
        request.setDeviceId(deviceId);
        return request;
    }

    private SyncMergeResolveRequestTo resolveRequest(String deviceId, SyncMergeResolutionTo... resolutions) {
        SyncMergeResolveRequestTo request = new SyncMergeResolveRequestTo();
        request.setDeviceId(deviceId);
        request.setResolutions(new ArrayList<>(List.of(resolutions)));
        return request;
    }

    private SyncMergeResolutionTo resolution(String localUuid, String serverUuid, SyncMergeDecision decision) {
        SyncMergeResolutionTo resolution = new SyncMergeResolutionTo();
        resolution.setLocalEntityUuid(localUuid);
        resolution.setServerEntityUuid(serverUuid);
        resolution.setDecision(decision);
        return resolution;
    }

    private void fieldMerge(SyncMergeResolutionTo resolution, String field, String side) {
        Map<String, JsonNode> merges = new HashMap<>();
        if (resolution.getFieldMerges() != null) {
            merges.putAll(resolution.getFieldMerges());
        }
        merges.put(field, JSON.getNodeFactory().textNode(side));
        resolution.setFieldMerges(merges);
    }

    private String tankPayload(String name, int volume) {
        return "{\"name\":\"" + name + "\",\"volume\":" + volume + ",\"active\":1}";
    }

    private int changeLogRowsOf(UserEntity user) {
        return (int) changeLogRepository.countByUserId(user.getId());
    }

    private SyncChangeLogEntity latestRow(UserEntity user, String category, String uuid) {
        return changeLogRepository.findFirstByUserIdAndEntityTypeAndEntityUuidOrderByRevisionDescIdDesc(
                user.getId(), category, uuid);
    }

    // ── ownership & device link (FR-049) ───────────────────────────────────────

    @Test
    void candidatesRejectUnknownUser() {
        assertThatThrownBy(() -> mergeService.candidates("ghost@example.com", candidatesRequest("device-1")))
                .isInstanceOf(SyncApiException.class)
                .satisfies(e -> {
                    SyncApiException ex = (SyncApiException) e;
                    assertThat(ex.getStatus()).isEqualTo(HttpStatus.FORBIDDEN);
                    assertThat(ex.getCode()).isEqualTo("SYNC_UNKNOWN_USER");
                });
    }

    @Test
    void candidatesUpsertDeviceLinkOnFirstContact() {
        UserEntity user = createTestUser("merge-device@example.com");

        // The merge review IS the linking flow: a never-seen device is NOT 403 — its link row
        // is upserted on first contact and the candidates are computed as usual (T086–T091).
        SyncMergeCandidatesResponseTo response =
                mergeService.candidates(user.getEmail(), candidatesRequest("fresh-device"));

        assertThat(response.getCandidates()).isEmpty();
        assertThat(deviceLinkRepository.findByUserIdAndDeviceId(user.getId(), "fresh-device")).isPresent();
    }

    @Test
    void candidatesRejectBlankDevice() {
        UserEntity user = createTestUser("merge-blank-device@example.com");

        assertThatThrownBy(() -> mergeService.candidates(user.getEmail(), candidatesRequest("  ")))
                .isInstanceOf(SyncApiException.class)
                .satisfies(e -> {
                    SyncApiException ex = (SyncApiException) e;
                    assertThat(ex.getStatus()).isEqualTo(HttpStatus.FORBIDDEN);
                    assertThat(ex.getCode()).isEqualTo("SYNC_UNKNOWN_DEVICE");
                });
    }

    @Test
    void resolveRejectBlankDevice() {
        UserEntity user = createTestUser("merge-resolve-device@example.com");

        assertThatThrownBy(() -> mergeService.resolve(user.getEmail(),
                resolveRequest("   ", resolution(TANK_LOCAL, TANK_SERVER, SyncMergeDecision.KEEP_BOTH))))
                .isInstanceOf(SyncApiException.class)
                .satisfies(e -> {
                    SyncApiException ex = (SyncApiException) e;
                    assertThat(ex.getCode()).isEqualTo("SYNC_UNKNOWN_DEVICE");
                });
    }

    // ── candidate detection (US4 AS3: detection only, both snapshots) ─────────

    @Test
    void candidatesEmptyWhenNoDuplicates() {
        UserEntity user = createTestUser("merge-disjoint@example.com");
        link(user.getId(), "device-1");
        recordCreate(user, "tank", TANK_SERVER, tankPayload("Reef One", 200));
        recordCreate(user, "tank", TANK_LOCAL, tankPayload("Reef Two", 400));

        SyncMergeCandidatesResponseTo response =
                mergeService.candidates(user.getEmail(), candidatesRequest("device-1"));

        assertThat(response.getCandidates()).isEmpty();
    }

    @Test
    void candidatesDetectDuplicateTanksByName() {
        UserEntity user = createTestUser("merge-tank@example.com");
        link(user.getId(), "device-1");
        long serverSeq = recordCreate(user, "tank", TANK_SERVER, tankPayload("Reef", 200));
        recordCreate(user, "tank", TANK_LOCAL, tankPayload("REEF ", 400));

        SyncMergeCandidatesResponseTo response =
                mergeService.candidates(user.getEmail(), candidatesRequest("device-1"));

        assertThat(response.getCandidates()).hasSize(1);
        SyncMergeCandidateTo candidate = response.getCandidates().get(0);
        // The entity that existed longer (lower first change-seq) is labelled server.
        assertThat(candidate.getServerEntityUuid()).isEqualTo(TANK_SERVER);
        assertThat(candidate.getLocalEntityUuid()).isEqualTo(TANK_LOCAL);
        assertThat(candidate.getEntityType()).isEqualTo("tank");
        assertThat(candidate.getSimilarity()).isEqualTo("tankName");
        // Both snapshots are attached for the review UI (US4 AS3).
        assertThat(candidate.getLocalSnapshot()).isNotNull();
        assertThat(candidate.getLocalSnapshot().path("volume").asInt()).isEqualTo(400);
        assertThat(candidate.getServerSnapshot()).isNotNull();
        assertThat(candidate.getServerSnapshot().path("volume").asInt()).isEqualTo(200);
        // Sanity: the server entity really is the older one.
        assertThat(serverSeq).isPositive();
    }

    @Test
    void candidatesDetectDuplicateFishBySpeciesAndTankName() {
        UserEntity user = createTestUser("merge-fish@example.com");
        link(user.getId(), "device-1");
        recordCreate(user, "tank", TANK_SERVER, tankPayload("Reef", 200));
        String fishPayload = "{\"tankId\":\"" + TANK_SERVER + "\",\"role\":\"Clownfish\"}";
        recordCreate(user, "fish_stock", FISH_SERVER, fishPayload);
        String fishPayloadLocal = "{\"tankId\":\"" + TANK_SERVER + "\",\"role\":\"clownfish\"}";
        recordCreate(user, "fish_stock", FISH_LOCAL, fishPayloadLocal);

        SyncMergeCandidatesResponseTo response =
                mergeService.candidates(user.getEmail(), candidatesRequest("device-1"));

        assertThat(response.getCandidates()).hasSize(1);
        SyncMergeCandidateTo candidate = response.getCandidates().get(0);
        assertThat(candidate.getEntityType()).isEqualTo("fish_stock");
        assertThat(candidate.getSimilarity()).isEqualTo("species+tankName");
        assertThat(candidate.getServerEntityUuid()).isEqualTo(FISH_SERVER);
        assertThat(candidate.getLocalEntityUuid()).isEqualTo(FISH_LOCAL);
    }

    @Test
    void candidatesDoNotPairFishOfDifferentTanks() {
        UserEntity user = createTestUser("merge-fish-tanks@example.com");
        link(user.getId(), "device-1");
        recordCreate(user, "tank", TANK_SERVER, tankPayload("Reef One", 200));
        recordCreate(user, "tank", TANK_LOCAL, tankPayload("Reef Two", 400));
        String fishA = "{\"tankId\":\"" + TANK_SERVER + "\",\"role\":\"Clownfish\"}";
        String fishB = "{\"tankId\":\"" + TANK_LOCAL + "\",\"role\":\"Clownfish\"}";
        recordCreate(user, "fish_stock", FISH_SERVER, fishA);
        recordCreate(user, "fish_stock", FISH_LOCAL, fishB);

        SyncMergeCandidatesResponseTo response =
                mergeService.candidates(user.getEmail(), candidatesRequest("device-1"));

        // Same species, different tank names → no deterministic match.
        assertThat(response.getCandidates()).isEmpty();
    }

    @Test
    void candidatesDetectDuplicateMeasurementsByFingerprint() {
        UserEntity user = createTestUser("merge-meas@example.com");
        link(user.getId(), "device-1");
        recordCreate(user, "tank", TANK_SERVER, tankPayload("Reef", 200));
        String measurement = "{\"tankId\":\"" + TANK_SERVER + "\",\"parameterRef\":\"" + PARAM_REF
                + "\",\"value\":8.1,\"measuredAt\":\"2026-01-05T10:30:00\"}";
        recordCreate(user, "measurement", MEAS_SERVER, measurement);
        recordCreate(user, "measurement", MEAS_LOCAL, measurement);

        SyncMergeCandidatesResponseTo response =
                mergeService.candidates(user.getEmail(), candidatesRequest("device-1"));

        assertThat(response.getCandidates()).hasSize(1);
        SyncMergeCandidateTo candidate = response.getCandidates().get(0);
        assertThat(candidate.getEntityType()).isEqualTo("measurement");
        assertThat(candidate.getSimilarity()).isEqualTo("measurementFingerprint");
        assertThat(candidate.getServerEntityUuid()).isEqualTo(MEAS_SERVER);
        assertThat(candidate.getLocalEntityUuid()).isEqualTo(MEAS_LOCAL);
    }

    @Test
    void candidatesSkipTombstonedEntities() {
        UserEntity user = createTestUser("merge-tombstone@example.com");
        link(user.getId(), "device-1");
        recordCreate(user, "tank", TANK_SERVER, tankPayload("Reef", 200));
        recordCreate(user, "tank", TANK_LOCAL, tankPayload("Reef", 400));
        tombstone(user, "tank", TANK_LOCAL);

        SyncMergeCandidatesResponseTo response =
                mergeService.candidates(user.getEmail(), candidatesRequest("device-1"));

        assertThat(response.getCandidates()).isEmpty();
    }

    @Test
    void candidatesAreIsolatedPerUser() {
        UserEntity alice = createTestUser("merge-alice@example.com");
        UserEntity bob = createTestUser("merge-bob@example.com");
        link(alice.getId(), "device-shared");
        link(bob.getId(), "device-shared");
        recordCreate(alice, "tank", TANK_SERVER, tankPayload("Reef", 200));
        recordCreate(alice, "tank", TANK_LOCAL, tankPayload("Reef", 400));

        // Bob's JWT sees only his own (empty) change stream — no cross-user leakage.
        SyncMergeCandidatesResponseTo bobResponse =
                mergeService.candidates(bob.getEmail(), candidatesRequest("device-shared"));
        assertThat(bobResponse.getCandidates()).isEmpty();

        SyncMergeCandidatesResponseTo aliceResponse =
                mergeService.candidates(alice.getEmail(), candidatesRequest("device-shared"));
        assertThat(aliceResponse.getCandidates()).hasSize(1);
    }

    // ── resolution outcomes (US4 AS3/AS4) ─────────────────────────────────────

    @Test
    void resolveKeepLocalTombstonesServerEntity() {
        // The whole fixture must COMMIT (REQUIRES_NEW, independent of this test's rolled-back
        // transaction): the DomainChangeObserver records its create rows only in the post-commit
        // drain, and the revision assertions below rely on those observer rows (fixture create =
        // rev 2, the service's delete then takes MAX(revision) + 1 = rev 3). The change-log rows
        // are committed in the SAME transaction so the drain's findMaxRevision sees them and
        // assigns rev 2, not rev 1. The domain projection rows also make the applier's delete
        // observable below.
        UserEntity user = independentTx().execute(tx -> {
            UserEntity u = createTestUser("merge-keeplocal@example.com");
            link(u.getId(), "device-1");
            recordCreate(u, "tank", TANK_SERVER, tankPayload("Reef", 200));
            recordCreate(u, "tank", TANK_LOCAL, tankPayload("Reef", 400));
            aquariumRepository.saveAndFlush(domainTank(u, TANK_SERVER, "Reef"));
            aquariumRepository.saveAndFlush(domainTank(u, TANK_LOCAL, "Reef"));
            return u;
        });

        SyncMergeResolveResponseTo response = mergeService.resolve(user.getEmail(),
                resolveRequest("device-1", resolution(TANK_LOCAL, TANK_SERVER, SyncMergeDecision.KEEP_LOCAL)));

        assertThat(response.getResults()).hasSize(1);
        SyncMergeResolutionResultTo result = response.getResults().get(0);
        assertThat(result.isApplied()).isTrue();
        assertThat(result.getDecision()).isEqualTo(SyncMergeDecision.KEEP_LOCAL);

        // The server copy is tombstoned: delete change at the next revision + tombstone row.
        // (Revision 3, not 2: saving the domain fixture above also recorded a create row
        // via the DomainChangeObserver, T096 — the tombstone takes MAX(revision) + 1.)
        SyncChangeLogEntity serverLatest = latestRow(user, "tank", TANK_SERVER);
        assertThat(serverLatest.getOp()).isEqualTo("delete");
        assertThat(serverLatest.getRevision()).isEqualTo(3);
        assertThat(tombstoneRepository.findByUserIdAndEntityTypeAndEntityUuid(
                user.getId(), "tank", TANK_SERVER)).isPresent();

        // The local copy stays live, untouched (its newest row is the observer's create
        // from the domain fixture save — still a live entity, no tombstone).
        SyncChangeLogEntity localLatest = latestRow(user, "tank", TANK_LOCAL);
        assertThat(localLatest.getOp()).isEqualTo("create");
        assertThat(localLatest.getRevision()).isEqualTo(2);
        assertThat(tombstoneRepository.findByUserIdAndEntityTypeAndEntityUuid(
                user.getId(), "tank", TANK_LOCAL)).isEmpty();

        // Domain projection: the server copy is physically gone, the local one survives.
        assertThat(aquariumRepository.findByUuid(TANK_SERVER)).isEmpty();
        assertThat(aquariumRepository.findByUuid(TANK_LOCAL)).isPresent();
    }

    @Test
    void resolveKeepRemoteTombstonesLocalEntity() {
        UserEntity user = createTestUser("merge-keepremote@example.com");
        link(user.getId(), "device-1");
        recordCreate(user, "tank", TANK_SERVER, tankPayload("Reef", 200));
        recordCreate(user, "tank", TANK_LOCAL, tankPayload("Reef", 400));

        SyncMergeResolveResponseTo response = mergeService.resolve(user.getEmail(),
                resolveRequest("device-1", resolution(TANK_LOCAL, TANK_SERVER, SyncMergeDecision.KEEP_REMOTE)));

        assertThat(response.getResults().get(0).isApplied()).isTrue();

        // The local copy is tombstoned; the server copy stays live.
        assertThat(latestRow(user, "tank", TANK_LOCAL).getOp()).isEqualTo("delete");
        assertThat(tombstoneRepository.findByUserIdAndEntityTypeAndEntityUuid(
                user.getId(), "tank", TANK_LOCAL)).isPresent();
        assertThat(latestRow(user, "tank", TANK_SERVER).getOp()).isEqualTo("create");
        assertThat(tombstoneRepository.findByUserIdAndEntityTypeAndEntityUuid(
                user.getId(), "tank", TANK_SERVER)).isEmpty();
    }

    @Test
    void resolveKeepBothLeavesBothEntitiesLive() {
        UserEntity user = createTestUser("merge-keepboth@example.com");
        link(user.getId(), "device-1");
        recordCreate(user, "tank", TANK_SERVER, tankPayload("Reef", 200));
        recordCreate(user, "tank", TANK_LOCAL, tankPayload("Reef", 400));
        int rowsBefore = changeLogRowsOf(user);

        SyncMergeResolveResponseTo response = mergeService.resolve(user.getEmail(),
                resolveRequest("device-1", resolution(TANK_LOCAL, TANK_SERVER, SyncMergeDecision.KEEP_BOTH)));

        assertThat(response.getResults().get(0).isApplied()).isTrue();
        // Pure no-op: no new change-log rows, no tombstones.
        assertThat(changeLogRowsOf(user)).isEqualTo(rowsBefore);
        assertThat(tombstoneRepository.findByUserIdAndEntityTypeAndEntityUuid(
                user.getId(), "tank", TANK_SERVER)).isEmpty();
        assertThat(tombstoneRepository.findByUserIdAndEntityTypeAndEntityUuid(
                user.getId(), "tank", TANK_LOCAL)).isEmpty();
        // Both stay live → the pair remains an open conflict.
        assertThat(response.getOpenConflicts()).isEqualTo(1);
    }

    @Test
    void resolveMergeFieldsMergesIntoLocalAndTombstonesServer() {
        UserEntity user = createTestUser("merge-mergefields@example.com");
        link(user.getId(), "device-1");
        recordCreate(user, "tank", TANK_SERVER, tankPayload("Reef", 200));
        recordCreate(user, "tank", TANK_LOCAL, tankPayload("Reef", 400));

        SyncMergeResolutionTo resolution = resolution(TANK_LOCAL, TANK_SERVER, SyncMergeDecision.MERGE_FIELDS);
        // Take the server's volume; every unlisted field keeps the local value.
        fieldMerge(resolution, "volume", "remote");

        SyncMergeResolveResponseTo response = mergeService.resolve(user.getEmail(),
                resolveRequest("device-1", resolution));

        assertThat(response.getResults().get(0).isApplied()).isTrue();

        // The survivor is the LOCAL uuid (one stable identity on both clients, US4 AS4):
        // an update change at revision 2 with the merged document.
        SyncChangeLogEntity localLatest = latestRow(user, "tank", TANK_LOCAL);
        assertThat(localLatest.getOp()).isEqualTo("update");
        assertThat(localLatest.getRevision()).isEqualTo(2);
        JsonNode merged = JSON.readTree(localLatest.getPayload());
        assertThat(merged.path("volume").asInt()).isEqualTo(200);   // from the server side
        assertThat(merged.path("name").asText()).isEqualTo("Reef");  // unlisted → local value
        assertThat(merged.path("active").asInt()).isEqualTo(1);      // unlisted → local value

        // The server copy is tombstoned.
        assertThat(latestRow(user, "tank", TANK_SERVER).getOp()).isEqualTo("delete");
        assertThat(tombstoneRepository.findByUserIdAndEntityTypeAndEntityUuid(
                user.getId(), "tank", TANK_SERVER)).isPresent();
    }

    @Test
    void resolveMergeFieldsTakesLocalSideExplicitly() {
        UserEntity user = createTestUser("merge-mergelocal@example.com");
        link(user.getId(), "device-1");
        recordCreate(user, "tank", TANK_SERVER, tankPayload("Reef", 200));
        recordCreate(user, "tank", TANK_LOCAL, tankPayload("Reef", 400));

        SyncMergeResolutionTo resolution = resolution(TANK_LOCAL, TANK_SERVER, SyncMergeDecision.MERGE_FIELDS);
        fieldMerge(resolution, "volume", "local");

        SyncMergeResolveResponseTo response = mergeService.resolve(user.getEmail(),
                resolveRequest("device-1", resolution));

        assertThat(response.getResults().get(0).isApplied()).isTrue();
        JsonNode merged = JSON.readTree(latestRow(user, "tank", TANK_LOCAL).getPayload());
        assertThat(merged.path("volume").asInt()).isEqualTo(400);   // explicitly the local side
    }

    @Test
    void resolveMergeFieldsRejectsNonSelectorValue() {
        UserEntity user = createTestUser("merge-badselector@example.com");
        link(user.getId(), "device-1");
        recordCreate(user, "tank", TANK_SERVER, tankPayload("Reef", 200));
        recordCreate(user, "tank", TANK_LOCAL, tankPayload("Reef", 400));
        int rowsBefore = changeLogRowsOf(user);

        SyncMergeResolutionTo resolution = resolution(TANK_LOCAL, TANK_SERVER, SyncMergeDecision.MERGE_FIELDS);
        // A raw value (not a "local"/"remote" selector) is not a valid side selection.
        Map<String, JsonNode> merges = new HashMap<>();
        merges.put("volume", JSON.getNodeFactory().numberNode(200));
        resolution.setFieldMerges(merges);

        SyncMergeResolveResponseTo response = mergeService.resolve(user.getEmail(),
                resolveRequest("device-1", resolution));

        SyncMergeResolutionResultTo result = response.getResults().get(0);
        assertThat(result.isApplied()).isFalse();
        assertThat(result.getDetail()).isNotBlank();
        // No state change: no new change-log rows, no tombstones.
        assertThat(changeLogRowsOf(user)).isEqualTo(rowsBefore);
        assertThat(tombstoneRepository.findByUserIdAndEntityTypeAndEntityUuid(
                user.getId(), "tank", TANK_SERVER)).isEmpty();
    }

    @Test
    void resolveRejectsResolutionForNonLiveEntity() {
        UserEntity user = createTestUser("merge-nonlive@example.com");
        link(user.getId(), "device-1");
        recordCreate(user, "tank", TANK_SERVER, tankPayload("Reef", 200));
        recordCreate(user, "tank", TANK_LOCAL, tankPayload("Reef", 400));
        tombstone(user, "tank", TANK_SERVER);

        SyncMergeResolveResponseTo response = mergeService.resolve(user.getEmail(),
                resolveRequest("device-1", resolution(TANK_LOCAL, TANK_SERVER, SyncMergeDecision.KEEP_LOCAL)));

        SyncMergeResolutionResultTo result = response.getResults().get(0);
        assertThat(result.isApplied()).isFalse();
        assertThat(result.getDetail()).isNotBlank();
        // The local entity must not have been touched by the failed resolution.
        assertThat(latestRow(user, "tank", TANK_LOCAL).getOp()).isEqualTo("create");
        assertThat(tombstoneRepository.findByUserIdAndEntityTypeAndEntityUuid(
                user.getId(), "tank", TANK_LOCAL)).isEmpty();
    }

    @Test
    void resolveRejectsResolutionForUnknownEntity() {
        UserEntity user = createTestUser("merge-unknown@example.com");
        link(user.getId(), "device-1");
        recordCreate(user, "tank", TANK_SERVER, tankPayload("Reef", 200));

        SyncMergeResolveResponseTo response = mergeService.resolve(user.getEmail(),
                resolveRequest("device-1", resolution(TANK_LOCAL, TANK_SERVER, SyncMergeDecision.KEEP_LOCAL)));

        SyncMergeResolutionResultTo result = response.getResults().get(0);
        assertThat(result.isApplied()).isFalse();
        assertThat(result.getDetail()).isNotBlank();
    }

    @Test
    void resolveReportsRemainingOpenConflicts() {
        UserEntity user = createTestUser("merge-openconflicts@example.com");
        link(user.getId(), "device-1");
        // Two duplicate pairs: two tanks with the same name, and a second pair.
        recordCreate(user, "tank", TANK_SERVER, tankPayload("Reef", 200));
        recordCreate(user, "tank", TANK_LOCAL, tankPayload("Reef", 400));
        String otherServer = "01920000-0000-7000-8000-0000000000e1";
        String otherLocal = "01920000-0000-7000-8000-0000000000e2";
        recordCreate(user, "tank", otherServer, tankPayload("Lagoon", 100));
        recordCreate(user, "tank", otherLocal, tankPayload("Lagoon", 300));

        // Resolve only the first pair.
        SyncMergeResolveResponseTo response = mergeService.resolve(user.getEmail(),
                resolveRequest("device-1", resolution(TANK_LOCAL, TANK_SERVER, SyncMergeDecision.KEEP_LOCAL)));

        assertThat(response.getResults().get(0).isApplied()).isTrue();
        // The second pair is still open.
        assertThat(response.getOpenConflicts()).isEqualTo(1);
    }

    @Test
    void resolveAppliesResolutionsInRequestOrder() {
        UserEntity user = createTestUser("merge-order@example.com");
        link(user.getId(), "device-1");
        recordCreate(user, "tank", TANK_SERVER, tankPayload("Reef", 200));
        recordCreate(user, "tank", TANK_LOCAL, tankPayload("Reef", 400));
        String otherServer = "01920000-0000-7000-8000-0000000000e1";
        String otherLocal = "01920000-0000-7000-8000-0000000000e2";
        recordCreate(user, "tank", otherServer, tankPayload("Lagoon", 100));
        recordCreate(user, "tank", otherLocal, tankPayload("Lagoon", 300));

        SyncMergeResolveResponseTo response = mergeService.resolve(user.getEmail(),
                resolveRequest("device-1",
                        resolution(otherLocal, otherServer, SyncMergeDecision.KEEP_BOTH),
                        resolution(TANK_LOCAL, TANK_SERVER, SyncMergeDecision.KEEP_REMOTE)));

        // Results in request order.
        assertThat(response.getResults()).hasSize(2);
        assertThat(response.getResults().get(0).getLocalEntityUuid()).isEqualTo(otherLocal);
        assertThat(response.getResults().get(1).getLocalEntityUuid()).isEqualTo(TANK_LOCAL);
        assertThat(response.getResults().get(0).isApplied()).isTrue();
        assertThat(response.getResults().get(1).isApplied()).isTrue();

        // keep_remote tombstones the LOCAL copy of the second pair.
        assertThat(latestRow(user, "tank", TANK_LOCAL).getOp()).isEqualTo("delete");
        // keep_both leaves the first pair fully live → still one open conflict.
        assertThat(latestRow(user, "tank", otherServer).getOp()).isEqualTo("create");
        assertThat(latestRow(user, "tank", otherLocal).getOp()).isEqualTo("create");
        assertThat(response.getOpenConflicts()).isEqualTo(1);
    }

    // ── helpers ────────────────────────────────────────────────────────────────

    private AquariumEntity domainTank(UserEntity user, String uuid, String name) {
        AquariumEntity tank = new AquariumEntity();
        tank.setUuid(uuid);
        tank.setUser(user);
        tank.setDescription(name);
        tank.setActive(true);
        return tank;
    }

}
