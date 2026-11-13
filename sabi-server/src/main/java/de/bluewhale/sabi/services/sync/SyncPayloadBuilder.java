/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.services.sync;

import de.bluewhale.sabi.persistence.model.AquariumEntity;
import de.bluewhale.sabi.persistence.model.Auditable;
import de.bluewhale.sabi.persistence.model.MeasurementEntity;
import de.bluewhale.sabi.persistence.model.TankCoralStockEntity;
import de.bluewhale.sabi.persistence.model.TankFishStockEntity;
import de.bluewhale.sabi.persistence.model.TankInvertebrateStockEntity;
import de.bluewhale.sabi.persistence.repositories.AquariumRepository;
import de.bluewhale.sabi.persistence.repositories.CoralCatalogueRepository;
import de.bluewhale.sabi.persistence.repositories.FishCatalogueEntryRepository;
import de.bluewhale.sabi.persistence.repositories.InvertebrateCatalogueRepository;
import de.bluewhale.sabi.persistence.repositories.UnitRepository;
import org.springframework.stereotype.Component;
import tools.jackson.databind.json.JsonMapper;
import tools.jackson.databind.node.ArrayNode;
import tools.jackson.databind.node.ObjectNode;

import java.time.LocalDate;
import java.time.ZoneId;
import java.util.Date;
import java.util.Optional;
import java.util.function.Function;

/**
 * Builds the canonical change-log payload (data-model.md §1.2 field names) from a legacy
 * domain entity — the reverse of {@link SyncDomainApplier}'s wire→entity mapping.
 *
 * <p>Shared by the two paths that turn domain state into change-log entries:
 * {@link DomainChangeObserver} (T096, every live domain write) and
 * {@link ChangeLogBackfillService} (T097, legacy rows without change-log coverage). A webclient
 * change therefore round-trips to the app with exactly the field names an app push uses, no
 * matter which path recorded it. UUID references are resolved from the legacy numeric FKs;
 * absent references are omitted (the applier and the client treat absent as null).
 */
@Component
public class SyncPayloadBuilder {

    /** Canonical document serialization (data-model.md §1.2 field names). */
    private static final JsonMapper JSON = new JsonMapper();

    private final AquariumRepository aquariumRepository;

    private final UnitRepository unitRepository;

    private final FishCatalogueEntryRepository fishCatalogueEntryRepository;

    private final CoralCatalogueRepository coralCatalogueRepository;

    private final InvertebrateCatalogueRepository invertebrateCatalogueRepository;

    public SyncPayloadBuilder(AquariumRepository aquariumRepository,
                              UnitRepository unitRepository,
                              FishCatalogueEntryRepository fishCatalogueEntryRepository,
                              CoralCatalogueRepository coralCatalogueRepository,
                              InvertebrateCatalogueRepository invertebrateCatalogueRepository) {
        this.aquariumRepository = aquariumRepository;
        this.unitRepository = unitRepository;
        this.fishCatalogueEntryRepository = fishCatalogueEntryRepository;
        this.coralCatalogueRepository = coralCatalogueRepository;
        this.invertebrateCatalogueRepository = invertebrateCatalogueRepository;
    }

    /**
     * The canonical document for one of the five sync entities.
     *
     * @throws IllegalStateException for a non-sync entity (defensive: callers pass the
     *                               observer's five entity types or backfill loads)
     */
    public String payloadOf(Object entity) {
        ObjectNode root = JSON.createObjectNode();
        if (entity instanceof AquariumEntity e) {
            mapTank(e, root);
        } else if (entity instanceof TankFishStockEntity e) {
            mapFish(e, root);
        } else if (entity instanceof TankCoralStockEntity e) {
            mapCoral(e, root);
        } else if (entity instanceof TankInvertebrateStockEntity e) {
            mapInvertebrate(e, root);
        } else if (entity instanceof MeasurementEntity e) {
            mapMeasurement(e, root);
        } else {
            throw new IllegalStateException("Unsupported sync entity: " + entity.getClass().getName());
        }
        return JSON.writeValueAsString(root);
    }

    private void mapTank(AquariumEntity e, ObjectNode root) {
        if (e.getDescription() != null) {
            root.put("name", e.getDescription());
        }
        if (e.getSize() != null) {
            root.put("volume", e.getSize().longValue());
        }
        if (e.getSizeUnit() != null) {
            root.put("sizeUnit", e.getSizeUnit().name());
        }
        if (e.getWaterType() != null) {
            root.put("waterType", e.getWaterType().name());
        }
        root.put("active", Boolean.TRUE.equals(e.getActive()) ? 1L : 0L);
        putDate(root, "inceptionDate", e.getInceptionDate());
        if (e.getEcosystemType() != null) {
            root.put("ecosystemType", e.getEcosystemType().name());
        }
    }

    private void mapFish(TankFishStockEntity e, ObjectNode root) {
        putUuid(root, "tankId", uuidOf(e.getAquariumId(), aquariumRepository::findById));
        putUuid(root, "catalogueRef", uuidOf(e.getFishCatalogueId(), fishCatalogueEntryRepository::findById));
        if (e.getCommonName() != null) {
            root.put("role", e.getCommonName());
        }
        if (e.getAddedOn() != null) {
            root.put("inceptionDate", e.getAddedOn().toString());
        }
        putDeparture(root, e.getExodusOn(), e.getDepartureNote());
    }

    private void mapCoral(TankCoralStockEntity e, ObjectNode root) {
        putUuid(root, "tankId", uuidOf(e.getAquariumId(), aquariumRepository::findById));
        putUuid(root, "catalogueRef", uuidOf(e.getCoralCatalogueId(), coralCatalogueRepository::findById));
        putDeparture(root, e.getDepartedOn(), e.getDepartureNote());
    }

    private void mapInvertebrate(TankInvertebrateStockEntity e, ObjectNode root) {
        putUuid(root, "tankId", uuidOf(e.getAquariumId(), aquariumRepository::findById));
        putUuid(root, "catalogueRef",
                uuidOf(e.getInvertebrateCatalogueId(), invertebrateCatalogueRepository::findById));
        if (e.getEcologicalRoles() != null && !e.getEcologicalRoles().isEmpty()) {
            ArrayNode roles = root.putArray("ecologicalRole");
            for (String role : e.getEcologicalRoles()) {
                roles.add(role);
            }
        }
        putDeparture(root, e.getDepartedOn(), e.getDepartureNote());
    }

    private void mapMeasurement(MeasurementEntity e, ObjectNode root) {
        if (e.getAquarium() != null) {
            putUuid(root, "tankId", uuidOf(e.getAquarium().getId(), aquariumRepository::findById));
        }
        putUuid(root, "unitRef", uuidOf(e.getUnitId(), unitRepository::findById));
        // The legacy measurement has no parameter column — the canonical field is
        // non-optional, so it carries the empty reference (the applier resolves the unit
        // via unitRef first anyway).
        root.put("parameterRef", "");
        root.put("value", (double) e.getMeasuredValue());
        if (e.getMeasuredOn() != null) {
            root.put("measuredAt", e.getMeasuredOn().toString());
        }
    }

    private static String uuidOf(Optional<? extends Auditable> found) {
        return found.map(Auditable::getUuid).orElse(null);
    }

    /** Resolves the UUID of a nullable FK reference — absent references stay absent. */
    private static <T> String uuidOf(T fk, Function<T, Optional<? extends Auditable>> lookup) {
        return fk == null ? null : uuidOf(lookup.apply(fk));
    }

    private static void putUuid(ObjectNode root, String field, String uuid) {
        if (uuid != null && !uuid.isBlank()) {
            root.put(field, uuid);
        }
    }

    /** ISO-8601 calendar date ("2024-05-01") — the applier parses it with LocalDate.parse. */
    private static void putDate(ObjectNode root, String field, Date value) {
        if (value != null) {
            // The driver materializes DATE columns as midnight in the JVM default zone; round
            // through that zone so the calendar day is preserved.
            root.put(field, value.toInstant().atZone(ZoneId.systemDefault()).toLocalDate().toString());
        }
    }

    /**
     * Canonical departure record {@code {"date": ..., "note": ...}} (the
     * CoralInput/InvertebrateInput.departureRecordJSON shape); omitted while the animal
     * is present. The legacy {@code departure_reason} has no canonical counterpart and is
     * not propagated.
     */
    private static void putDeparture(ObjectNode root, LocalDate date, String note) {
        if (date == null && (note == null || note.isBlank())) {
            return;
        }
        ObjectNode record = root.putObject("departureRecord");
        if (date != null) {
            record.put("date", date.toString());
        }
        if (note != null && !note.isBlank()) {
            record.put("note", note);
        }
    }

}
