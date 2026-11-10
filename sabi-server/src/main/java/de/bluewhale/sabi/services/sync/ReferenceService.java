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
import de.bluewhale.sabi.persistence.model.LocalizedParameterEntity;
import de.bluewhale.sabi.persistence.model.LocalizedUnitEntity;
import de.bluewhale.sabi.persistence.model.ParameterEntity;
import de.bluewhale.sabi.persistence.model.UnitEntity;
import de.bluewhale.sabi.persistence.repositories.CoralCatalogueI18nRepository;
import de.bluewhale.sabi.persistence.repositories.CoralCatalogueRepository;
import de.bluewhale.sabi.persistence.repositories.FishCatalogueEntryRepository;
import de.bluewhale.sabi.persistence.repositories.FishCatalogueI18nRepository;
import de.bluewhale.sabi.persistence.repositories.InvertebrateCatalogueI18nRepository;
import de.bluewhale.sabi.persistence.repositories.InvertebrateCatalogueRepository;
import de.bluewhale.sabi.persistence.repositories.LocalizedParameterRepository;
import de.bluewhale.sabi.persistence.repositories.LocalizedUnitRepository;
import de.bluewhale.sabi.persistence.repositories.ParameterRepository;
import de.bluewhale.sabi.persistence.repositories.UnitRepository;
import lombok.extern.slf4j.Slf4j;
import org.springframework.http.HttpStatus;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Transactional;
import tools.jackson.databind.JsonNode;
import tools.jackson.databind.json.JsonMapper;
import tools.jackson.databind.node.ObjectNode;

import java.time.LocalDateTime;
import java.time.ZoneOffset;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.HashSet;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Set;

/**
 * Serves the reference data refresh for the sync client (spec 008-native-ios-client,
 * T048, FR-009).
 *
 * <p>Contract (contracts/sync-api.md, GET /reference): one {@code kind} per request
 * ({@code unit}, {@code parameter}, {@code catalogue_fish}, {@code catalogue_coral},
 * {@code catalogue_invertebrate}), entries strictly newer than {@code sinceRevision}.
 * Reference data is global (no per-user filter) and read-only on the client — no outbox,
 * no cursors beyond {@code serverRevision}. The catalogues are small enough for a single
 * page, so {@code complete} is always true.
 *
 * <p>{@code serverRevision} is the UTC epoch seconds of the newest {@code lastmod_on}
 * across the parent row and its localized/i18n rows — an i18n-only edit still bumps the
 * revision, so a client that polled before the edit receives the update.
 *
 * <p>Document shapes (consumed by the iOS ReferenceRefresher):
 * <ul>
 *   <li>unit: {@code {uuid, name, symbol, serverRevision}} — {@code symbol} is the
 *       backend's {@code unit.name} (e.g. "KH", "°C"); {@code name} is the localized
 *       description with en → de fallback.</li>
 *   <li>parameter: {@code {uuid, name, unitRef, serverRevision}} — {@code unitRef} is
 *       the UUID of the belonging unit (logical reference, no FK on the client).</li>
 *   <li>catalogue_*: {@code {uuid, nameDe..nameIt, scientificName, serverRevision}} —
 *       one {@code nameXxx} per supported language (null when missing); only PUBLIC
 *       entries are synced.</li>
 * </ul>
 */
@Slf4j
@Service
public class ReferenceService {

    static final String KIND_UNIT = "unit";
    static final String KIND_PARAMETER = "parameter";
    static final String KIND_CATALOGUE_FISH = "catalogue_fish";
    static final String KIND_CATALOGUE_CORAL = "catalogue_coral";
    static final String KIND_CATALOGUE_INVERTEBRATE = "catalogue_invertebrate";

    /** Fallback order for the single {@code name} field of units/parameters. */
    private static final List<String> NAME_LANGUAGE_FALLBACK = List.of("en", "de");

    /** The five supported languages for the catalogue name fields (i18n rule). */
    private static final List<String> CATALOGUE_LANGUAGES = List.of("de", "en", "es", "fr", "it");

    private static final JsonMapper JSON = new JsonMapper();

    private final UnitRepository unitRepository;

    private final LocalizedUnitRepository localizedUnitRepository;

    private final ParameterRepository parameterRepository;

    private final LocalizedParameterRepository localizedParameterRepository;

    private final FishCatalogueEntryRepository fishCatalogueEntryRepository;

    private final FishCatalogueI18nRepository fishCatalogueI18nRepository;

    private final CoralCatalogueRepository coralCatalogueRepository;

    private final CoralCatalogueI18nRepository coralCatalogueI18nRepository;

    private final InvertebrateCatalogueRepository invertebrateCatalogueRepository;

    private final InvertebrateCatalogueI18nRepository invertebrateCatalogueI18nRepository;

    public ReferenceService(UnitRepository unitRepository,
                            LocalizedUnitRepository localizedUnitRepository,
                            ParameterRepository parameterRepository,
                            LocalizedParameterRepository localizedParameterRepository,
                            FishCatalogueEntryRepository fishCatalogueEntryRepository,
                            FishCatalogueI18nRepository fishCatalogueI18nRepository,
                            CoralCatalogueRepository coralCatalogueRepository,
                            CoralCatalogueI18nRepository coralCatalogueI18nRepository,
                            InvertebrateCatalogueRepository invertebrateCatalogueRepository,
                            InvertebrateCatalogueI18nRepository invertebrateCatalogueI18nRepository) {
        this.unitRepository = unitRepository;
        this.localizedUnitRepository = localizedUnitRepository;
        this.parameterRepository = parameterRepository;
        this.localizedParameterRepository = localizedParameterRepository;
        this.fishCatalogueEntryRepository = fishCatalogueEntryRepository;
        this.fishCatalogueI18nRepository = fishCatalogueI18nRepository;
        this.coralCatalogueRepository = coralCatalogueRepository;
        this.coralCatalogueI18nRepository = coralCatalogueI18nRepository;
        this.invertebrateCatalogueRepository = invertebrateCatalogueRepository;
        this.invertebrateCatalogueI18nRepository = invertebrateCatalogueI18nRepository;
    }

    /**
     * Serves one reference kind strictly newer than {@code sinceRevision}.
     *
     * @param kind the reference kind (case-insensitive, trimmed); null/unknown → 400
     * @param sinceRevision UTC epoch seconds; entries with revision ≤ sinceRevision are omitted
     * @return the single-page response ({@code complete} always true)
     * @throws SyncApiException 400 {@code SYNC_INVALID_KIND} for an unknown kind
     */
    @Transactional(readOnly = true)
    public SyncReferenceResponseTo reference(String kind, long sinceRevision) {
        String normalized = kind == null ? "" : kind.trim().toLowerCase(Locale.ROOT);
        List<JsonNode> entries = switch (normalized) {
            case KIND_UNIT -> unitEntries(sinceRevision);
            case KIND_PARAMETER -> parameterEntries(sinceRevision);
            case KIND_CATALOGUE_FISH -> fishCatalogueEntries(sinceRevision);
            case KIND_CATALOGUE_CORAL -> coralCatalogueEntries(sinceRevision);
            case KIND_CATALOGUE_INVERTEBRATE -> invertebrateCatalogueEntries(sinceRevision);
            default -> {
                log.warn("Rejected reference refresh: unknown kind '{}'", normalized);
                throw new SyncApiException(HttpStatus.BAD_REQUEST, "SYNC_INVALID_KIND",
                        "Unknown reference kind");
            }
        };

        SyncReferenceResponseTo response = new SyncReferenceResponseTo();
        response.setEntries(entries);
        response.setComplete(true);
        return response;
    }

    // ── units ──────────────────────────────────────────────────────────────────

    private List<JsonNode> unitEntries(long sinceRevision) {
        List<UnitEntity> units = unitRepository.findAll();
        Map<Integer, List<NamedRow>> localizedByUnitId = new HashMap<>();
        if (!units.isEmpty()) {
            for (LocalizedUnitEntity localized : localizedUnitRepository.findAllByUnitIdIn(
                    units.stream().map(UnitEntity::getId).toList())) {
                localizedByUnitId.computeIfAbsent(localized.getUnitId(), k -> new ArrayList<>())
                        .add(new NamedRow(localized.getLanguage(), localized.getDescription(),
                                localized.getLastmodOn()));
            }
        }

        List<JsonNode> entries = new ArrayList<>(units.size());
        for (UnitEntity unit : units) {
            List<NamedRow> localized = localizedByUnitId.getOrDefault(unit.getId(), List.of());
            long revision = revisionOf(unit.getLastmodOn(), localized);
            if (revision <= sinceRevision) {
                continue;
            }
            ObjectNode doc = JSON.createObjectNode();
            doc.put("uuid", unit.getUuid());
            // The backend's unit.name is the symbol ("KH", "°C"); the localized rows
            // carry the human-readable description.
            doc.put("symbol", unit.getName());
            putName(doc, "name", pickName(localized));
            doc.put("serverRevision", revision);
            entries.add(doc);
        }
        return entries;
    }

    // ── parameters ─────────────────────────────────────────────────────────────

    private List<JsonNode> parameterEntries(long sinceRevision) {
        List<ParameterEntity> parameters = parameterRepository.findAll();
        Map<Integer, List<NamedRow>> localizedByParameterId = new HashMap<>();
        if (!parameters.isEmpty()) {
            for (LocalizedParameterEntity localized : localizedParameterRepository.findAllByParameterIdIn(
                    parameters.stream().map(ParameterEntity::getId).toList())) {
                localizedByParameterId.computeIfAbsent(localized.getParameter_id(), k -> new ArrayList<>())
                        .add(new NamedRow(localized.getLanguage(), localized.getDescription(),
                                localized.getLastmodOn()));
            }
        }

        // unitRef: the UUID of the belonging unit (logical reference, no FK on the client).
        Map<Integer, String> unitUuidById = new HashMap<>();
        Set<Integer> unitIds = new HashSet<>();
        for (ParameterEntity parameter : parameters) {
            unitIds.add(parameter.getBelongingUnitId());
        }
        if (!unitIds.isEmpty()) {
            for (UnitEntity unit : unitRepository.findAllById(unitIds)) {
                unitUuidById.put(unit.getId(), unit.getUuid());
            }
        }

        List<JsonNode> entries = new ArrayList<>(parameters.size());
        for (ParameterEntity parameter : parameters) {
            List<NamedRow> localized = localizedByParameterId.getOrDefault(parameter.getId(), List.of());
            long revision = revisionOf(parameter.getLastmodOn(), localized);
            if (revision <= sinceRevision) {
                continue;
            }
            ObjectNode doc = JSON.createObjectNode();
            doc.put("uuid", parameter.getUuid());
            putName(doc, "name", pickName(localized));
            String unitRef = unitUuidById.get(parameter.getBelongingUnitId());
            if (unitRef == null) {
                doc.putNull("unitRef");
            } else {
                doc.put("unitRef", unitRef);
            }
            doc.put("serverRevision", revision);
            entries.add(doc);
        }
        return entries;
    }

    // ── catalogues (PUBLIC only) ───────────────────────────────────────────────

    private List<JsonNode> fishCatalogueEntries(long sinceRevision) {
        List<FishCatalogueEntryEntity> entries =
                fishCatalogueEntryRepository.findAllByStatusOrderByProposalDateAsc("PUBLIC");
        Map<Long, List<NamedRow>> i18nByCatalogueId = new HashMap<>();
        if (!entries.isEmpty()) {
            for (FishCatalogueI18nEntity i18n : fishCatalogueI18nRepository.findAllByCatalogueIdIn(
                    entries.stream().map(FishCatalogueEntryEntity::getId).toList())) {
                i18nByCatalogueId.computeIfAbsent(i18n.getCatalogueId(), k -> new ArrayList<>())
                        .add(new NamedRow(i18n.getLanguageCode(), i18n.getCommonName(),
                                i18n.getLastmodOn()));
            }
        }

        List<JsonNode> docs = new ArrayList<>(entries.size());
        for (FishCatalogueEntryEntity entry : entries) {
            List<NamedRow> i18n = i18nByCatalogueId.getOrDefault(entry.getId(), List.of());
            long revision = revisionOf(entry.getLastmodOn(), i18n);
            if (revision <= sinceRevision) {
                continue;
            }
            docs.add(catalogueDocument(entry.getUuid(), entry.getScientificName(), revision, i18n));
        }
        return docs;
    }

    private List<JsonNode> coralCatalogueEntries(long sinceRevision) {
        List<CoralCatalogueEntity> entries =
                coralCatalogueRepository.findByStatusOrderByProposalDateDesc("PUBLIC");
        Map<Long, List<NamedRow>> i18nByCatalogueId = new HashMap<>();
        if (!entries.isEmpty()) {
            for (CoralCatalogueI18nEntity i18n : coralCatalogueI18nRepository.findAllByCatalogueIdIn(
                    entries.stream().map(CoralCatalogueEntity::getId).toList())) {
                i18nByCatalogueId.computeIfAbsent(i18n.getCatalogueId(), k -> new ArrayList<>())
                        .add(new NamedRow(i18n.getLanguageCode(), i18n.getCommonName(),
                                i18n.getLastmodOn()));
            }
        }

        List<JsonNode> docs = new ArrayList<>(entries.size());
        for (CoralCatalogueEntity entry : entries) {
            List<NamedRow> i18n = i18nByCatalogueId.getOrDefault(entry.getId(), List.of());
            long revision = revisionOf(entry.getLastmodOn(), i18n);
            if (revision <= sinceRevision) {
                continue;
            }
            docs.add(catalogueDocument(entry.getUuid(), entry.getScientificName(), revision, i18n));
        }
        return docs;
    }

    private List<JsonNode> invertebrateCatalogueEntries(long sinceRevision) {
        List<InvertebrateCatalogueEntity> entries =
                invertebrateCatalogueRepository.findByStatusOrderByProposalDateDesc("PUBLIC");
        Map<Long, List<NamedRow>> i18nByCatalogueId = new HashMap<>();
        if (!entries.isEmpty()) {
            for (InvertebrateCatalogueI18nEntity i18n : invertebrateCatalogueI18nRepository.findAllByCatalogueIdIn(
                    entries.stream().map(InvertebrateCatalogueEntity::getId).toList())) {
                i18nByCatalogueId.computeIfAbsent(i18n.getCatalogueId(), k -> new ArrayList<>())
                        .add(new NamedRow(i18n.getLanguageCode(), i18n.getCommonName(),
                                i18n.getLastmodOn()));
            }
        }

        List<JsonNode> docs = new ArrayList<>(entries.size());
        for (InvertebrateCatalogueEntity entry : entries) {
            List<NamedRow> i18n = i18nByCatalogueId.getOrDefault(entry.getId(), List.of());
            long revision = revisionOf(entry.getLastmodOn(), i18n);
            if (revision <= sinceRevision) {
                continue;
            }
            docs.add(catalogueDocument(entry.getUuid(), entry.getScientificName(), revision, i18n));
        }
        return docs;
    }

    // ── document building ──────────────────────────────────────────────────────

    private static ObjectNode catalogueDocument(String uuid, String scientificName, long revision,
                                                List<NamedRow> i18n) {
        ObjectNode doc = JSON.createObjectNode();
        doc.put("uuid", uuid);
        for (String language : CATALOGUE_LANGUAGES) {
            String name = null;
            for (NamedRow row : i18n) {
                if (language.equals(row.language())) {
                    name = row.text();
                    break;
                }
            }
            // "de" -> nameDe, "en" -> nameEn, ... (capitalize the full language code)
            String field = "name" + language.substring(0, 1).toUpperCase(Locale.ROOT)
                    + language.substring(1);
            putName(doc, field, name);
        }
        if (scientificName == null) {
            doc.putNull("scientificName");
        } else {
            doc.put("scientificName", scientificName);
        }
        doc.put("serverRevision", revision);
        return doc;
    }

    /** A localized description row (language, text, lastmod) of any reference entity. */
    private record NamedRow(String language, String text, LocalDateTime lastmodOn) {
    }

    /** First non-null description in the en → de fallback order; null when none. */
    private static String pickName(List<NamedRow> rows) {
        for (String language : NAME_LANGUAGE_FALLBACK) {
            for (NamedRow row : rows) {
                if (language.equals(row.language()) && row.text() != null) {
                    return row.text();
                }
            }
        }
        return null;
    }

    /** UTC epoch seconds of the newest lastmod across parent + children (null → 0). */
    private static long revisionOf(LocalDateTime parentLastmodOn, List<NamedRow> rows) {
        LocalDateTime newest = parentLastmodOn;
        for (NamedRow row : rows) {
            if (row.lastmodOn() != null && (newest == null || row.lastmodOn().isAfter(newest))) {
                newest = row.lastmodOn();
            }
        }
        return epochSecondOf(newest);
    }

    private static long epochSecondOf(LocalDateTime lastmodOn) {
        return lastmodOn == null ? 0L : lastmodOn.toInstant(ZoneOffset.UTC).getEpochSecond();
    }

    private static void putName(ObjectNode doc, String field, String name) {
        if (name == null) {
            doc.putNull(field);
        } else {
            doc.put(field, name);
        }
    }

}
