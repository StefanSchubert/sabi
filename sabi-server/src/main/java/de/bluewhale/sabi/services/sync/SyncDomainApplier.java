/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.services.sync;

import de.bluewhale.sabi.model.EcosystemType;
import de.bluewhale.sabi.model.SizeUnit;
import de.bluewhale.sabi.model.WaterType;
import de.bluewhale.sabi.model.sync.SyncOp;
import de.bluewhale.sabi.model.sync.SyncPushItemTo;
import de.bluewhale.sabi.persistence.model.AquariumEntity;
import de.bluewhale.sabi.persistence.model.CoralCatalogueEntity;
import de.bluewhale.sabi.persistence.model.FishCatalogueEntryEntity;
import de.bluewhale.sabi.persistence.model.InvertebrateCatalogueEntity;
import de.bluewhale.sabi.persistence.model.MeasurementEntity;
import de.bluewhale.sabi.persistence.model.ParameterEntity;
import de.bluewhale.sabi.persistence.model.TankCoralStockEntity;
import de.bluewhale.sabi.persistence.model.TankFishStockEntity;
import de.bluewhale.sabi.persistence.model.TankInvertebrateStockEntity;
import de.bluewhale.sabi.persistence.model.UnitEntity;
import de.bluewhale.sabi.persistence.model.UserEntity;
import de.bluewhale.sabi.persistence.repositories.AquariumRepository;
import de.bluewhale.sabi.persistence.repositories.CoralCatalogueRepository;
import de.bluewhale.sabi.persistence.repositories.FishCatalogueEntryRepository;
import de.bluewhale.sabi.persistence.repositories.InvertebrateCatalogueRepository;
import de.bluewhale.sabi.persistence.repositories.MeasurementRepository;
import de.bluewhale.sabi.persistence.repositories.ParameterRepository;
import de.bluewhale.sabi.persistence.repositories.TankCoralStockRepository;
import de.bluewhale.sabi.persistence.repositories.TankFishStockRepository;
import de.bluewhale.sabi.persistence.repositories.TankInvertebrateStockRepository;
import de.bluewhale.sabi.persistence.repositories.UnitRepository;
import jakarta.persistence.EntityManager;
import lombok.extern.slf4j.Slf4j;
import org.springframework.stereotype.Service;
import tools.jackson.databind.JsonNode;

import java.time.LocalDate;
import java.time.LocalDateTime;
import java.time.ZoneOffset;
import java.time.format.DateTimeParseException;
import java.util.ArrayList;
import java.util.Date;
import java.util.List;
import java.util.Optional;
import java.util.function.Function;

/**
 * Materializes accepted sync pushes into the legacy domain tables (spec 008-native-ios-client,
 * US3). The webclient reads domain tables via the legacy REST API — an accepted app push must
 * therefore produce the same DB state as the equivalent legacy operation, or the round-trip
 * (app → webclient) is broken.
 *
 * <p><b>Canonical payload format</b>: the push payload is the iOS canonical document
 * (data-model.md §1.2 field names, e.g. tank {@code name}/{@code volume}). The mappings below
 * translate those fields onto the server entities, resolving UUID references to numeric FKs.
 *
 * <p><b>Best-effort semantics</b>: the change log is the source of truth for sync; the domain
 * tables are a legacy projection. An unresolvable UUID reference (e.g. a fish whose tank never
 * reached the server) skips the domain write with a WARN — it must NOT fail the push batch.
 * Other exceptions propagate and roll back the whole batch (the client retries).
 *
 * <p><b>Observer suppression</b>: domain writes are performed while the T096 change-log
 * observer is suppressed ({@link SyncChangeLogSuppression}) — the push already recorded its own
 * change-log entry. The flush happens INSIDE the suppression window so lifecycle callbacks fire
 * while the flag is active (managed-entity updates only fire at flush time).
 *
 * <p><b>Delete semantics</b>: individual deletes are physical (mirrors the legacy
 * deletePhysically). A tank delete physically removes its fish and measurements first
 * (fish.aquarium_id and measurement.aquarium_id are RESTRICT) and then the aquarium itself —
 * coral/invertebrate rows cascade via FK. This corrects legacy removeTank, whose soft-deleted
 * fish rows would block the physical aquarium delete (RESTRICT).
 *
 * <p>Logs are PII-free (FR-051): user_id and UUIDs only, never emails or names.
 */
@Slf4j
@Service
public class SyncDomainApplier {

    /** Wire category names (data-model.md §1.2). */
    static final String CATEGORY_TANK = "tank";
    static final String CATEGORY_FISH_STOCK = "fish_stock";
    static final String CATEGORY_MEASUREMENT = "measurement";
    static final String CATEGORY_CORAL_STOCK = "coral_stock";
    static final String CATEGORY_INVERTEBRATE_STOCK = "invertebrate_stock";

    /** Fallback for NOT NULL name fields without a canonical counterpart. */
    private static final String UNKNOWN_NAME = "Unknown";

    /** NOT NULL invertebrate field with no canonical counterpart — placeholder default. */
    private static final String DEFAULT_TAXONOMIC_CATEGORY = "CRUSTACEAN";

    private final AquariumRepository aquariumRepository;
    private final TankFishStockRepository fishStockRepository;
    private final MeasurementRepository measurementRepository;
    private final TankCoralStockRepository coralStockRepository;
    private final TankInvertebrateStockRepository invertebrateStockRepository;
    private final UnitRepository unitRepository;
    private final ParameterRepository parameterRepository;
    private final FishCatalogueEntryRepository fishCatalogueEntryRepository;
    private final CoralCatalogueRepository coralCatalogueRepository;
    private final InvertebrateCatalogueRepository invertebrateCatalogueRepository;
    private final SyncChangeLogSuppression suppression;
    private final EntityManager entityManager;

    public SyncDomainApplier(AquariumRepository aquariumRepository,
                             TankFishStockRepository fishStockRepository,
                             MeasurementRepository measurementRepository,
                             TankCoralStockRepository coralStockRepository,
                             TankInvertebrateStockRepository invertebrateStockRepository,
                             UnitRepository unitRepository,
                             ParameterRepository parameterRepository,
                             FishCatalogueEntryRepository fishCatalogueEntryRepository,
                             CoralCatalogueRepository coralCatalogueRepository,
                             InvertebrateCatalogueRepository invertebrateCatalogueRepository,
                             SyncChangeLogSuppression suppression,
                             EntityManager entityManager) {
        this.aquariumRepository = aquariumRepository;
        this.fishStockRepository = fishStockRepository;
        this.measurementRepository = measurementRepository;
        this.coralStockRepository = coralStockRepository;
        this.invertebrateStockRepository = invertebrateStockRepository;
        this.unitRepository = unitRepository;
        this.parameterRepository = parameterRepository;
        this.fishCatalogueEntryRepository = fishCatalogueEntryRepository;
        this.coralCatalogueRepository = coralCatalogueRepository;
        this.invertebrateCatalogueRepository = invertebrateCatalogueRepository;
        this.suppression = suppression;
        this.entityManager = entityManager;
    }

    /**
     * Materializes one ACCEPTED push item into the domain tables (no-op for categories
     * without a domain projection). See the class javadoc for semantics.
     */
    public void apply(UserEntity user, SyncPushItemTo item) {
        suppression.suppress();
        boolean failed = false;
        try {
            switch (item.getCategory()) {
                case CATEGORY_TANK -> applyTank(user, item);
                case CATEGORY_FISH_STOCK -> applyFishStock(user, item);
                case CATEGORY_MEASUREMENT -> applyMeasurement(user, item);
                case CATEGORY_CORAL_STOCK -> applyCoralStock(user, item);
                case CATEGORY_INVERTEBRATE_STOCK -> applyInvertebrateStock(user, item);
                default -> log.debug("No domain materialization for category {}", item.getCategory());
            }
        } catch (RuntimeException e) {
            failed = true;
            throw e;
        } finally {
            // Flush inside the suppression window: @PostUpdate/@PostRemove of managed
            // entities fire at flush time — they must see the flag as active (T096).
            if (!failed) {
                entityManager.flush();
            }
            suppression.clear();
        }
    }

    // ── tank ───────────────────────────────────────────────────────────────────

    private void applyTank(UserEntity user, SyncPushItemTo item) {
        AquariumEntity entity = aquariumRepository.findByUuid(item.getEntityUuid()).orElse(null);

        if (item.getOp() == SyncOp.DELETE) {
            if (entity != null) {
                deleteTankCascade(entity);
            }
            return;
        }

        JsonNode p = item.getPayload();
        if (entity == null) {
            entity = new AquariumEntity();
            // Caller-set uuid is preserved by Auditable.assignUuidIfAbsent() (@PrePersist).
            entity.setUuid(item.getEntityUuid());
            entity.setUser(user);
        }

        // The payload is the FULL canonical document — mapped fields are replaced, not patched.
        String name = text(p, "name");
        entity.setDescription(name != null ? name : UNKNOWN_NAME); // NOT NULL
        Long volume = asLong(p, "volume");
        entity.setSize(volume == null || volume > Integer.MAX_VALUE ? null : volume.intValue());
        entity.setSizeUnit(parseEnum(text(p, "sizeUnit"), SizeUnit.class));
        WaterType waterType = parseEnum(text(p, "waterType"), WaterType.class);
        entity.setWaterType(waterType != null ? waterType : WaterType.SEA_WATER); // NOT NULL
        entity.setActive(p.path("active").asLong(1L) == 1L); // NOT NULL, canonical default 1
        entity.setInceptionDate(toDate(parseDate(text(p, "inceptionDate"))));
        entity.setEcosystemType(parseEnum(text(p, "ecosystemType"), EcosystemType.class));
        aquariumRepository.save(entity);
    }

    /**
     * Physically removes the tank and its dependent rows. Fish and measurements are deleted
     * per entity — EclipseLink cleans the fish_role_assignment join rows, and removing the
     * entities from the persistence context keeps the L1 cache consistent within the push
     * batch transaction. This corrects legacy removeTank, which soft-deletes its fish:
     * fish.aquarium_id is RESTRICT, so the soft-deleted rows still block the physical
     * aquarium delete. Coral/invertebrate rows cascade via FK (CASCADE).
     */
    private void deleteTankCascade(AquariumEntity tank) {
        for (TankFishStockEntity fish : fishStockRepository.findAllByAquariumId(tank.getId())) {
            fishStockRepository.delete(fish);
        }
        for (MeasurementEntity measurement : measurementRepository.findByAquarium_Id(tank.getId())) {
            measurementRepository.delete(measurement);
        }
        aquariumRepository.delete(tank);
    }

    // ── fish_stock ─────────────────────────────────────────────────────────────

    private void applyFishStock(UserEntity user, SyncPushItemTo item) {
        TankFishStockEntity entity = fishStockRepository.findByUuidAndDeletedAtIsNull(item.getEntityUuid()).orElse(null);

        if (item.getOp() == SyncOp.DELETE) {
            // Physical delete — mirrors legacy deletePhysically.
            if (entity != null) {
                fishStockRepository.delete(entity);
            }
            return;
        }

        JsonNode p = item.getPayload();
        AquariumEntity tank = resolveRequiredTank(user, item, p);
        if (tank == null) {
            return;
        }
        FishCatalogueEntryEntity catalogue = resolveByUuid(user, text(p, "catalogueRef"),
                fishCatalogueEntryRepository::findByUuid);

        if (entity == null) {
            entity = new TankFishStockEntity();
            entity.setUuid(item.getEntityUuid());
        }
        entity.setUser(user);
        entity.setAquariumId(tank.getId()); // NOT NULL scalar FK
        entity.setFishCatalogueId(catalogue == null ? null : catalogue.getId());

        // commonName is NOT NULL: role → catalogue scientific name → placeholder.
        String commonName = text(p, "role");
        if (commonName == null && catalogue != null) {
            commonName = catalogue.getScientificName();
        }
        entity.setCommonName(commonName != null ? commonName : UNKNOWN_NAME);
        entity.setScientificName(catalogue == null ? null : catalogue.getScientificName());

        LocalDate addedOn = parseDate(text(p, "inceptionDate"));
        entity.setAddedOn(addedOn != null ? addedOn : LocalDate.now()); // NOT NULL
        fishStockRepository.save(entity);
    }

    // ── measurement ────────────────────────────────────────────────────────────

    private void applyMeasurement(UserEntity user, SyncPushItemTo item) {
        MeasurementEntity entity = measurementRepository.findByUuid(item.getEntityUuid()).orElse(null);

        if (item.getOp() == SyncOp.DELETE) {
            // Physical delete — the entity has no soft-delete column.
            if (entity != null) {
                measurementRepository.delete(entity);
            }
            return;
        }

        JsonNode p = item.getPayload();
        AquariumEntity tank = resolveRequiredTank(user, item, p);
        if (tank == null) {
            return;
        }
        Integer unitId = resolveUnit(user, item, p);
        if (unitId == null) {
            return;
        }

        if (entity == null) {
            entity = new MeasurementEntity();
            entity.setUuid(item.getEntityUuid());
        }
        entity.setUser(user);
        entity.setAquarium(tank); // NOT NULL
        entity.setUnitId(unitId); // NOT NULL
        entity.setMeasuredValue((float) p.path("value").asDouble(0.0));
        LocalDateTime measuredOn = parseDateTime(text(p, "measuredAt"));
        entity.setMeasuredOn(measuredOn != null ? measuredOn : LocalDateTime.now()); // NOT NULL
        measurementRepository.save(entity);
    }

    /**
     * unitId is NOT NULL: resolve the canonical {@code unitRef} first, fall back to the
     * parameter's belonging unit ({@code parameterRef}). Null when neither resolves.
     */
    private Integer resolveUnit(UserEntity user, SyncPushItemTo item, JsonNode p) {
        String unitRef = text(p, "unitRef");
        if (unitRef != null) {
            UnitEntity unit = resolveByUuid(user, unitRef, unitRepository::findByUuid);
            if (unit != null) {
                return unit.getId();
            }
        }
        String parameterRef = text(p, "parameterRef");
        if (parameterRef != null) {
            ParameterEntity parameter = resolveByUuid(user, parameterRef,
                    parameterRepository::findByUuid);
            if (parameter != null) {
                return parameter.getBelongingUnitId();
            }
        }
        log.warn("Sync materialization: measurement unit unresolvable: user_id={}, entity_uuid={}",
                user.getId(), item.getEntityUuid());
        return null;
    }

    // ── coral_stock ────────────────────────────────────────────────────────────

    private void applyCoralStock(UserEntity user, SyncPushItemTo item) {
        TankCoralStockEntity entity = coralStockRepository.findByUuidAndDeletedAtIsNull(item.getEntityUuid()).orElse(null);

        if (item.getOp() == SyncOp.DELETE) {
            // Physical delete — mirrors legacy deletePhysically.
            if (entity != null) {
                coralStockRepository.delete(entity);
            }
            return;
        }

        JsonNode p = item.getPayload();
        AquariumEntity tank = resolveRequiredTank(user, item, p);
        if (tank == null) {
            return;
        }
        CoralCatalogueEntity catalogue = resolveByUuid(user, text(p, "catalogueRef"),
                coralCatalogueRepository::findByUuid);

        if (entity == null) {
            entity = new TankCoralStockEntity();
            entity.setUuid(item.getEntityUuid());
        }
        entity.setUser(user);
        entity.setAquariumId(tank.getId()); // NOT NULL scalar FK
        entity.setCoralCatalogueId(catalogue == null ? null : catalogue.getId());
        String speciesName = catalogue == null ? null : catalogue.getScientificName();
        entity.setSpeciesName(speciesName != null ? speciesName : UNKNOWN_NAME); // NOT NULL
        entity.setScientificName(catalogue == null ? null : catalogue.getScientificName());
        entity.setAddedOn(LocalDate.now()); // NOT NULL; the canonical document carries no date
        coralStockRepository.save(entity);
    }

    // ── invertebrate_stock ─────────────────────────────────────────────────────

    private void applyInvertebrateStock(UserEntity user, SyncPushItemTo item) {
        TankInvertebrateStockEntity entity =
                invertebrateStockRepository.findByUuidAndDeletedAtIsNull(item.getEntityUuid()).orElse(null);

        if (item.getOp() == SyncOp.DELETE) {
            // Physical delete — mirrors the legacy stock services.
            if (entity != null) {
                invertebrateStockRepository.delete(entity);
            }
            return;
        }

        JsonNode p = item.getPayload();
        AquariumEntity tank = resolveRequiredTank(user, item, p);
        if (tank == null) {
            return;
        }
        InvertebrateCatalogueEntity catalogue = resolveByUuid(user, text(p, "catalogueRef"),
                invertebrateCatalogueRepository::findByUuid);

        if (entity == null) {
            entity = new TankInvertebrateStockEntity();
            entity.setUuid(item.getEntityUuid());
        }
        entity.setUser(user);
        entity.setAquariumId(tank.getId()); // NOT NULL scalar FK
        entity.setInvertebrateCatalogueId(catalogue == null ? null : catalogue.getId());
        String speciesName = catalogue == null ? null : catalogue.getScientificName();
        entity.setSpeciesName(speciesName != null ? speciesName : UNKNOWN_NAME); // NOT NULL
        entity.setScientificName(catalogue == null ? null : catalogue.getScientificName());
        entity.setTaxonomicCategory(DEFAULT_TAXONOMIC_CATEGORY); // NOT NULL, no canonical source
        entity.setAddedOn(LocalDate.now()); // NOT NULL; the canonical document carries no date

        List<String> roles = new ArrayList<>();
        JsonNode rolesNode = p.path("ecologicalRole");
        if (rolesNode.isArray()) {
            for (JsonNode role : rolesNode) {
                if (role.isTextual() && !role.asText().isBlank()) {
                    roles.add(role.asText());
                }
            }
        }
        entity.setEcologicalRoles(roles);
        invertebrateStockRepository.save(entity);
    }

    // ── reference resolution + payload helpers ─────────────────────────────────

    /**
     * Resolves the REQUIRED tank reference of a child document. Returns null (with a WARN)
     * when it is missing or unknown — the domain write is skipped, the change log stays
     * the source of truth.
     */
    private AquariumEntity resolveRequiredTank(UserEntity user, SyncPushItemTo item, JsonNode p) {
        String tankUuid = text(p, "tankId");
        if (tankUuid == null) {
            log.warn("Sync materialization: missing tankId reference: user_id={}, category={}, "
                    + "entity_uuid={}", user.getId(), item.getCategory(), item.getEntityUuid());
            return null;
        }
        return resolveByUuid(user, tankUuid, aquariumRepository::findByUuid);
    }

    /**
     * UUID → entity lookup. Null for an absent reference (allowed for nullable refs) or a
     * reference the server does not know (WARN, PII-free: user_id + uuid only).
     */
    private <T> T resolveByUuid(UserEntity user, String uuid, Function<String, Optional<T>> lookup) {
        if (uuid == null || uuid.isBlank()) {
            return null;
        }
        T found = lookup.apply(uuid).orElse(null);
        if (found == null) {
            log.warn("Sync materialization: referenced entity unknown: user_id={}, uuid={}",
                    user.getId(), uuid);
        }
        return found;
    }

    /** Text field of the payload document (null when absent or not textual). */
    private static String text(JsonNode p, String field) {
        JsonNode v = p.path(field);
        return v.isTextual() ? v.asText() : null;
    }

    /** Numeric field of the payload document (null when absent or not a number). */
    private static Long asLong(JsonNode p, String field) {
        JsonNode v = p.path(field);
        return v.isNumber() ? v.asLong() : null;
    }

    /** ISO-8601 date ("2024-05-01") → LocalDate, null when absent/unparseable. */
    private static LocalDate parseDate(String s) {
        if (s == null || s.isBlank()) {
            return null;
        }
        try {
            return LocalDate.parse(s);
        } catch (DateTimeParseException e) {
            return null;
        }
    }

    /** ISO-8601 timestamp → LocalDateTime, null when absent/unparseable. */
    private static LocalDateTime parseDateTime(String s) {
        if (s == null || s.isBlank()) {
            return null;
        }
        try {
            return LocalDateTime.parse(s);
        } catch (DateTimeParseException e) {
            return null;
        }
    }

    /** LocalDate → java.util.Date at UTC midnight (the entity uses @Temporal(DATE)). */
    private static Date toDate(LocalDate d) {
        return d == null ? null : Date.from(d.atStartOfDay(ZoneOffset.UTC).toInstant());
    }

    /** Enum field of the payload (exact name match), null when absent/unparseable. */
    private static <E extends Enum<E>> E parseEnum(String s, Class<E> type) {
        if (s == null || s.isBlank()) {
            return null;
        }
        try {
            return Enum.valueOf(type, s);
        } catch (IllegalArgumentException e) {
            return null;
        }
    }

}
