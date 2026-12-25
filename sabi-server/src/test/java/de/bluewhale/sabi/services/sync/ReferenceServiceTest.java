/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.services.sync;

import de.bluewhale.sabi.model.sync.SyncReferenceResponseTo;
import de.bluewhale.sabi.persistence.model.CoralCatalogueEntity;
import de.bluewhale.sabi.persistence.model.CoralCatalogueI18nEntity;
import de.bluewhale.sabi.persistence.model.FishCatalogueEntryEntity;
import de.bluewhale.sabi.persistence.model.FishCatalogueI18nEntity;
import de.bluewhale.sabi.persistence.model.InvertebrateCatalogueEntity;
import de.bluewhale.sabi.persistence.model.InvertebrateCatalogueI18nEntity;
import de.bluewhale.sabi.persistence.model.ParameterEntity;
import de.bluewhale.sabi.persistence.repositories.CoralCatalogueI18nRepository;
import de.bluewhale.sabi.persistence.repositories.CoralCatalogueRepository;
import de.bluewhale.sabi.persistence.repositories.FishCatalogueEntryRepository;
import de.bluewhale.sabi.persistence.repositories.FishCatalogueI18nRepository;
import de.bluewhale.sabi.persistence.repositories.InvertebrateCatalogueI18nRepository;
import de.bluewhale.sabi.persistence.repositories.InvertebrateCatalogueRepository;
import de.bluewhale.sabi.persistence.repositories.ParameterRepository;
import de.bluewhale.sabi.util.TestContainerVersions;
import jakarta.persistence.EntityManager;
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
import tools.jackson.databind.JsonNode;

import java.time.LocalDateTime;
import java.time.ZoneOffset;
import java.util.UUID;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

/**
 * Integration tests for the reference data refresh (spec 008-native-ios-client, T048, FR-009).
 *
 * <p>Pins the contract of {@code GET /api/v1/sync/reference} (contracts/sync-api.md):
 * the five reference kinds, the document shapes (unit symbol + localized name, parameter
 * unitRef, catalogue per-language names), the strictly-greater {@code sinceRevision}
 * filter, the max(parent, children) revision semantics, and PUBLIC-only catalogues.
 * Reference data is global — no user is involved (unlike the change pull).
 *
 * <p>Test-DB facts (Flyway-migrated, seed data visible): the {@code unit} table has
 * <b>no AUTO_INCREMENT</b> on {@code id}, so unit/localized rows are inserted via native SQL
 * with explicit ids (9001+ range) and <b>future</b> {@code lastmod_on} timestamps — this makes
 * the epoch-second revisions fully deterministic and keeps the seeded rows (lastmod ≈ container
 * start) strictly older than every test row. Catalogue assertions are uuid-based (present /
 * absent), never exact list sizes, because the seed data contains a PUBLIC fish entry.
 *
 * @author Stefan Schubert
 */
@SpringBootTest
@Testcontainers
@Tag("IntegrationTest")
@Transactional
@DirtiesContext
public class ReferenceServiceTest implements TestContainerVersions {

    @Container
    @ServiceConnection
    static MariaDBContainer<?> mariaDBContainer = new MariaDBContainer<>(MARIADB_12_2_2).withDatabaseName("sabi");

    @Autowired
    ReferenceService referenceService;

    @Autowired
    EntityManager em;

    @Autowired
    ParameterRepository parameterRepository;

    @Autowired
    FishCatalogueEntryRepository fishCatalogueEntryRepository;

    @Autowired
    FishCatalogueI18nRepository fishCatalogueI18nRepository;

    @Autowired
    CoralCatalogueRepository coralCatalogueRepository;

    @Autowired
    CoralCatalogueI18nRepository coralCatalogueI18nRepository;

    @Autowired
    InvertebrateCatalogueRepository invertebrateCatalogueRepository;

    @Autowired
    InvertebrateCatalogueI18nRepository invertebrateCatalogueI18nRepository;

    @AfterAll
    static void cleanup() {
        mariaDBContainer.stop();
    }

    // ── helpers ────────────────────────────────────────────────────────────────

    /** A unit row inserted via native SQL (unit.id has no AUTO_INCREMENT in the Flyway schema). */
    private record TestUnit(int id, String symbol, String uuid, LocalDateTime lastmodOn) {
    }

    private TestUnit insertUnit(int id, String symbol, LocalDateTime lastmodOn) {
        String uuid = UUID.randomUUID().toString();
        em.createNativeQuery("INSERT INTO unit (id, name, uuid, created_on, lastmod_on) "
                + "VALUES (?, ?, ?, ?, ?)")
                .setParameter(1, id)
                .setParameter(2, symbol)
                .setParameter(3, uuid)
                .setParameter(4, lastmodOn)
                .setParameter(5, lastmodOn)
                .executeUpdate();
        return new TestUnit(id, symbol, uuid, lastmodOn);
    }

    private void insertLocalizedUnit(int unitId, String language, String description,
                                     LocalDateTime lastmodOn) {
        em.createNativeQuery("INSERT INTO localized_unit (unit_id, description, language, uuid, "
                + "created_on, lastmod_on) VALUES (?, ?, ?, ?, ?, ?)")
                .setParameter(1, unitId)
                .setParameter(2, description)
                .setParameter(3, language)
                .setParameter(4, UUID.randomUUID().toString())
                .setParameter(5, lastmodOn)
                .setParameter(6, lastmodOn)
                .executeUpdate();
    }

    private void insertLocalizedParameter(int parameterId, String language, String description,
                                          LocalDateTime lastmodOn) {
        em.createNativeQuery("INSERT INTO localized_parameter (parameter_id, description, language, "
                + "uuid, created_on, lastmod_on) VALUES (?, ?, ?, ?, ?, ?)")
                .setParameter(1, parameterId)
                .setParameter(2, description)
                .setParameter(3, language)
                .setParameter(4, UUID.randomUUID().toString())
                .setParameter(5, lastmodOn)
                .setParameter(6, lastmodOn)
                .executeUpdate();
    }

    private ParameterEntity createParameter(int unitId) {
        ParameterEntity parameter = new ParameterEntity();
        parameter.setBelongingUnitId(unitId);
        return parameterRepository.saveAndFlush(parameter);
    }

    private FishCatalogueEntryEntity createFish(String scientificName, String status) {
        FishCatalogueEntryEntity entry = new FishCatalogueEntryEntity();
        entry.setScientificName(scientificName);
        entry.setStatus(status);
        return fishCatalogueEntryRepository.saveAndFlush(entry);
    }

    private FishCatalogueI18nEntity fishI18n(FishCatalogueEntryEntity entry, String languageCode,
                                             String commonName) {
        FishCatalogueI18nEntity i18n = new FishCatalogueI18nEntity();
        i18n.setCatalogueId(entry.getId());
        i18n.setLanguageCode(languageCode);
        i18n.setCommonName(commonName);
        return fishCatalogueI18nRepository.saveAndFlush(i18n);
    }

    private CoralCatalogueEntity createCoral(String scientificName, String status) {
        CoralCatalogueEntity entry = new CoralCatalogueEntity();
        entry.setScientificName(scientificName);
        entry.setStatus(status);
        // NOT NULL columns — EclipseLink inserts an explicit NULL when the field is unset.
        entry.setCareLevel("MODERATE");
        entry.setClassification("SPS");
        return coralCatalogueRepository.saveAndFlush(entry);
    }

    private CoralCatalogueI18nEntity coralI18n(CoralCatalogueEntity entry, String languageCode,
                                               String commonName) {
        CoralCatalogueI18nEntity i18n = new CoralCatalogueI18nEntity();
        i18n.setCatalogueId(entry.getId());
        i18n.setLanguageCode(languageCode);
        i18n.setCommonName(commonName);
        return coralCatalogueI18nRepository.saveAndFlush(i18n);
    }

    private InvertebrateCatalogueEntity createInvertebrate(String scientificName, String status) {
        InvertebrateCatalogueEntity entry = new InvertebrateCatalogueEntity();
        entry.setScientificName(scientificName);
        entry.setStatus(status);
        return invertebrateCatalogueRepository.saveAndFlush(entry);
    }

    private InvertebrateCatalogueI18nEntity invertebrateI18n(InvertebrateCatalogueEntity entry,
                                                             String languageCode, String commonName) {
        InvertebrateCatalogueI18nEntity i18n = new InvertebrateCatalogueI18nEntity();
        i18n.setCatalogueId(entry.getId());
        i18n.setLanguageCode(languageCode);
        i18n.setCommonName(commonName);
        return invertebrateCatalogueI18nRepository.saveAndFlush(i18n);
    }

    private static long epochSecond(LocalDateTime lastmodOn) {
        return lastmodOn == null ? 0L : lastmodOn.toInstant(ZoneOffset.UTC).getEpochSecond();
    }

    /** Future timestamp — guarantees the test row is strictly newer than every seeded row. */
    private static LocalDateTime nowPlusOneHour() {
        return LocalDateTime.now().plusHours(1);
    }

    /** Blocks until the UTC second counter advances (for JPA-inserted rows with now() lastmod). */
    private static void advanceToNextSecond() throws InterruptedException {
        long current = System.currentTimeMillis() / 1000;
        while (System.currentTimeMillis() / 1000 == current) {
            Thread.sleep(20);
        }
    }

    private static JsonNode entryWithUuid(SyncReferenceResponseTo response, String uuid) {
        return response.getEntries().stream()
                .filter(e -> uuid.equals(e.get("uuid").asText()))
                .findFirst()
                .orElseThrow(() -> new AssertionError("no entry with uuid " + uuid));
    }

    private static void assertAbsent(SyncReferenceResponseTo response, String uuid) {
        assertThat(response.getEntries())
                .noneMatch(e -> uuid.equals(e.get("uuid").asText()));
    }

    // ── units ──────────────────────────────────────────────────────────────────

    @Test
    void unitDocumentCarriesSymbolLocalizedNameAndRevision() {
        LocalDateTime t = nowPlusOneHour();
        TestUnit unit = insertUnit(9001, "°C", t);
        insertLocalizedUnit(9001, "en", "Degrees Celsius", t);

        SyncReferenceResponseTo response = referenceService.reference("unit", 0);
        assertThat(response.isComplete()).isTrue();

        JsonNode doc = entryWithUuid(response, unit.uuid());
        // The backend's unit.name is the symbol; the localized description is the name.
        assertThat(doc.get("symbol").asText()).isEqualTo("°C");
        assertThat(doc.get("name").asText()).isEqualTo("Degrees Celsius");   // en before de
        assertThat(doc.get("serverRevision").asLong()).isEqualTo(epochSecond(t));
    }

    @Test
    void unitNameFallsBackToGermanWhenEnglishIsMissing() {
        TestUnit unit = insertUnit(9002, "KH", nowPlusOneHour());
        insertLocalizedUnit(9002, "de", "Karbonathärte", nowPlusOneHour());

        JsonNode doc = entryWithUuid(referenceService.reference("unit", 0), unit.uuid());
        assertThat(doc.get("name").asText()).isEqualTo("Karbonathärte");
    }

    @Test
    void unitRevisionIsTheMaxOfParentAndLocalizedRows() {
        LocalDateTime parentLastmod = nowPlusOneHour();
        LocalDateTime localizedLastmod = parentLastmod.plusSeconds(5);
        TestUnit unit = insertUnit(9003, "mg/l", parentLastmod);
        insertLocalizedUnit(9003, "en", "Milligrams per litre", localizedLastmod);

        JsonNode doc = entryWithUuid(referenceService.reference("unit", 0), unit.uuid());
        // The localized row is newer than the parent — its lastmod wins.
        assertThat(doc.get("serverRevision").asLong())
                .isEqualTo(epochSecond(localizedLastmod))
                .isGreaterThan(epochSecond(parentLastmod));
    }

    // ── parameters ─────────────────────────────────────────────────────────────

    @Test
    void parameterDocumentCarriesUnitRefUuidAndLocalizedName() {
        LocalDateTime t = nowPlusOneHour();
        TestUnit unit = insertUnit(9004, "°C", t);
        ParameterEntity parameter = createParameter(unit.id());
        insertLocalizedParameter(parameter.getId(), "de", "Temperatur", t.plusSeconds(5));

        JsonNode doc = entryWithUuid(referenceService.reference("parameter", 0), parameter.getUuid());
        assertThat(doc.get("unitRef").asText()).isEqualTo(unit.uuid());
        assertThat(doc.get("name").asText()).isEqualTo("Temperatur");
        // localized_parameter (t+5s) is newer than the JPA-inserted parent (≈ now).
        assertThat(doc.get("serverRevision").asLong()).isEqualTo(epochSecond(t.plusSeconds(5)));
    }

    // ── sinceRevision filter (strictly greater) ────────────────────────────────

    @Test
    void sinceRevisionFilterIsStrictlyGreater() {
        LocalDateTime t1 = nowPlusOneHour();
        LocalDateTime t2 = t1.plusSeconds(5);
        TestUnit first = insertUnit(9005, "KH", t1);
        TestUnit second = insertUnit(9006, "°C", t2);

        // Strictly after first's revision: only the second test unit — the seeded units
        // are older (lastmod ≈ container start) and first itself is excluded (strict >).
        SyncReferenceResponseTo tail = referenceService.reference("unit", epochSecond(t1));
        assertThat(tail.getEntries()).hasSize(1);
        assertThat(entryWithUuid(tail, second.uuid()).get("serverRevision").asLong())
                .isGreaterThan(epochSecond(t1));

        // At the newest revision: nothing left.
        SyncReferenceResponseTo none = referenceService.reference("unit", epochSecond(t2));
        assertThat(none.getEntries()).isEmpty();
        assertThat(none.isComplete()).isTrue();

        // first must not leak into the tail
        assertAbsent(tail, first.uuid());
    }

    // ── catalogues (PUBLIC only, per-language names) ───────────────────────────

    @Test
    void fishCatalogueSyncsPublicEntriesOnlyWithPerLanguageNames() {
        FishCatalogueEntryEntity publicFish = createFish("Pomacentrus moluccensis", "PUBLIC");
        fishI18n(publicFish, "en", "Clown Goby");
        fishI18n(publicFish, "de", "Kleiner Seebär");
        fishI18n(publicFish, "es", "Góbido payaso");
        fishI18n(publicFish, "fr", "Gobie clown");
        FishCatalogueEntryEntity pendingFish = createFish("Chromis viridis", "PENDING");

        SyncReferenceResponseTo response = referenceService.reference("catalogue_fish", 0);

        JsonNode doc = entryWithUuid(response, publicFish.getUuid());
        assertThat(doc.get("scientificName").asText()).isEqualTo("Pomacentrus moluccensis");
        assertThat(doc.get("nameEn").asText()).isEqualTo("Clown Goby");
        assertThat(doc.get("nameDe").asText()).isEqualTo("Kleiner Seebär");
        assertThat(doc.get("nameEs").asText()).isEqualTo("Góbido payaso");
        assertThat(doc.get("nameFr").asText()).isEqualTo("Gobie clown");
        assertThat(doc.get("nameIt").isNull()).isTrue();    // missing language → null
        assertAbsent(response, pendingFish.getUuid());      // PENDING must not be synced
    }

    @Test
    void catalogueI18nEditBumpsTheRevision() throws InterruptedException {
        FishCatalogueEntryEntity fish = createFish("Amphiprion percula", "PUBLIC");
        advanceToNextSecond();
        FishCatalogueI18nEntity i18n = fishI18n(fish, "en", "Percula Clownfish");

        // Polling from the parent's own lastmod still yields the entry (i18n is newer).
        SyncReferenceResponseTo response = referenceService.reference(
                "catalogue_fish", epochSecond(fish.getLastmodOn()));
        JsonNode doc = entryWithUuid(response, fish.getUuid());
        assertThat(doc.get("serverRevision").asLong())
                .isEqualTo(epochSecond(i18n.getLastmodOn()))
                .isGreaterThan(epochSecond(fish.getLastmodOn()));
    }

    @Test
    void coralCatalogueKindSyncsPublicEntriesOnly() {
        CoralCatalogueEntity publicCoral = createCoral("Euphyllia paradixels", "PUBLIC");
        coralI18n(publicCoral, "en", "Paradise Torch Coral");
        CoralCatalogueEntity pendingCoral = createCoral("Acropora millepora", "PENDING");

        SyncReferenceResponseTo response = referenceService.reference("catalogue_coral", 0);

        JsonNode doc = entryWithUuid(response, publicCoral.getUuid());
        assertThat(doc.get("nameEn").asText()).isEqualTo("Paradise Torch Coral");
        assertThat(doc.get("scientificName").asText()).isEqualTo("Euphyllia paradixels");
        assertAbsent(response, pendingCoral.getUuid());
    }

    @Test
    void invertebrateCatalogueKindSyncsPublicEntriesOnly() {
        InvertebrateCatalogueEntity publicInvertebrate = createInvertebrate("Clibanarius herbstii", "PUBLIC");
        invertebrateI18n(publicInvertebrate, "de", "Herbst-Königskrabbe");
        InvertebrateCatalogueEntity pendingInvertebrate = createInvertebrate("Stenocarcinus affinis", "PENDING");

        SyncReferenceResponseTo response = referenceService.reference("catalogue_invertebrate", 0);

        JsonNode doc = entryWithUuid(response, publicInvertebrate.getUuid());
        assertThat(doc.get("nameDe").asText()).isEqualTo("Herbst-Königskrabbe");
        assertAbsent(response, pendingInvertebrate.getUuid());
    }

    // ── kind validation & empty state ──────────────────────────────────────────

    @Test
    void unknownKindThrows400() {
        assertThatThrownBy(() -> referenceService.reference("bogus", 0))
                .isInstanceOf(SyncApiException.class)
                .satisfies(ex -> {
                    SyncApiException e = (SyncApiException) ex;
                    assertThat(e.getStatus()).isEqualTo(HttpStatus.BAD_REQUEST);
                    assertThat(e.getCode()).isEqualTo("SYNC_INVALID_KIND");
                });
    }

    @Test
    void nullKindThrows400() {
        assertThatThrownBy(() -> referenceService.reference(null, 0))
                .isInstanceOf(SyncApiException.class)
                .satisfies(ex -> {
                    SyncApiException e = (SyncApiException) ex;
                    assertThat(e.getStatus()).isEqualTo(HttpStatus.BAD_REQUEST);
                    assertThat(e.getCode()).isEqualTo("SYNC_INVALID_KIND");
                });
    }

    @Test
    void kindIsCaseInsensitiveAndTrimmed() {
        TestUnit unit = insertUnit(9007, "KH", nowPlusOneHour());

        JsonNode doc = entryWithUuid(referenceService.reference("  UNIT ", 0), unit.uuid());
        assertThat(doc.get("symbol").asText()).isEqualTo("KH");
    }

    @Test
    void emptyResponseWhenSinceRevisionIsInTheFuture() {
        // A sinceRevision beyond every existing lastmod (seed + none inserted) → empty page.
        SyncReferenceResponseTo response = referenceService.reference(
                "unit", epochSecond(LocalDateTime.now().plusYears(1)));
        assertThat(response.getEntries()).isEmpty();
        assertThat(response.isComplete()).isTrue();
    }

}
