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
import lombok.extern.slf4j.Slf4j;
import org.springframework.data.domain.PageRequest;
import org.springframework.http.HttpStatus;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Transactional;
import tools.jackson.databind.json.JsonMapper;

import java.util.ArrayList;
import java.util.List;

/**
 * Pulls remote changes for the sync client (spec 008-native-ios-client, T044, FR-028).
 *
 * <p>Contract (contracts/sync-api.md, GET /changes): one category per request, changes in
 * ascending {@code seq} order strictly after the requested cursor, idempotent re-pull.
 * Page size: default 500, hard cap 2000 (contracts/sync-protocol.md §4).
 *
 * <p>Security (FR-049): the acting user is always resolved from the JWT principal
 * (email) — cross-user data is structurally invisible because every query is filtered by
 * the resolved user id. An unresolvable principal (deleted account, stale token) is
 * rejected with 403 {@code SYNC_UNKNOWN_USER}. Logs are PII-free (FR-051).
 *
 * <p>{@code op=delete} carries no payload (FR-027). Tombstone metadata is not attached
 * yet — the {@code sync_tombstone} rows are written by the change-log writer (US3), so
 * until then the field is omitted on the wire ({@code @JsonInclude(NON_NULL)}).
 */
@Slf4j
@Service
public class ChangePullService {

    /** Default page size (contracts/sync-protocol.md §4). */
    static final int DEFAULT_PAGE_LIMIT = 500;

    /** Hard cap for the page size (contracts/sync-protocol.md §4). */
    static final int MAX_PAGE_LIMIT = 2000;

    private static final JsonMapper JSON = new JsonMapper();

    private final UserRepository userRepository;

    private final SyncChangeLogRepository changeLogRepository;

    public ChangePullService(UserRepository userRepository,
                             SyncChangeLogRepository changeLogRepository) {
        this.userRepository = userRepository;
        this.changeLogRepository = changeLogRepository;
    }

    /**
     * Pulls one page of changes for (user, category) strictly after {@code cursor}.
     *
     * @param userEmail the JWT principal (email) — never a value from the request
     * @param category  data category (e.g. {@code tank}, {@code measurement})
     * @param cursor    last acknowledged change-sequence (0 = from the beginning)
     * @param limit     page size; {@code null} or ≤ 0 → default 500, capped at 2000
     * @return the page; {@code complete} is true when no further changes exist for the
     *         category, {@code nextCursor} is the last seq of this page (0 when empty)
     * @throws SyncApiException 403 {@code SYNC_UNKNOWN_USER} when the user cannot be resolved
     */
    @Transactional(readOnly = true)
    public SyncChangesResponseTo pullChanges(String userEmail, String category, long cursor, Integer limit) {
        UserEntity user = userRepository.getByEmail(userEmail);
        if (user == null) {
            // User reference omitted: the entity is not resolved, and emails are PII (FR-051).
            log.warn("Rejected change pull: authenticated user not found in database");
            throw new SyncApiException(HttpStatus.FORBIDDEN, "SYNC_UNKNOWN_USER",
                    "Authenticated user could not be resolved");
        }

        int pageLimit = normalizeLimit(limit);
        // Fetch one row beyond the limit to detect whether a next page exists (idempotent,
        // single round trip — no separate count query).
        List<SyncChangeLogEntity> entries = changeLogRepository
                .findByIdGreaterThanAndUserIdAndEntityTypeOrderByIdAsc(
                        cursor, user.getId(), category, PageRequest.of(0, pageLimit + 1));

        boolean complete = entries.size() <= pageLimit;
        if (!complete) {
            entries = entries.subList(0, pageLimit);
        }

        List<SyncChangeTo> changes = new ArrayList<>(entries.size());
        for (SyncChangeLogEntity entry : entries) {
            changes.add(toDto(entry));
        }

        SyncChangesResponseTo response = new SyncChangesResponseTo();
        response.setCategory(category);
        response.setChanges(changes);
        response.setNextCursor(changes.isEmpty() ? 0 : changes.get(changes.size() - 1).getSeq());
        response.setComplete(complete);
        return response;
    }

    /** {@code null}/≤ 0 → default page size; above the cap → capped (sync-protocol.md §4). */
    private static int normalizeLimit(Integer limit) {
        if (limit == null || limit <= 0) {
            return DEFAULT_PAGE_LIMIT;
        }
        return Math.min(limit, MAX_PAGE_LIMIT);
    }

    /** Maps a change-log row to the wire DTO; delete ops carry no payload (FR-027). */
    private SyncChangeTo toDto(SyncChangeLogEntity entry) {
        SyncOp op = SyncOp.fromValue(entry.getOp());
        SyncChangeTo dto = new SyncChangeTo();
        dto.setSeq(entry.getId());
        dto.setOp(op);
        dto.setEntityUuid(entry.getEntityUuid());
        dto.setRevision(entry.getRevision().longValue());
        // FR-027: delete never carries a payload; absent payloads stay null on the wire.
        if (SyncOp.DELETE != op && entry.getPayload() != null) {
            dto.setPayload(JSON.readTree(entry.getPayload()));
        }
        return dto;
    }

}
