/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.services.sync;

import org.springframework.http.HttpStatus;

/**
 * Sync API error carrying the HTTP status and a machine-readable {@code code}
 * (contracts/sync-api.md: problem JSON with {@code status}, {@code code}, {@code detail}).
 * Thrown by the sync services and translated to a problem JSON response once in the
 * controller. Detail messages must be PII-free (FR-051): no emails or user names,
 * only {@code user_id} references.
 */
public class SyncApiException extends RuntimeException {

    private final HttpStatus status;

    private final String code;

    private final String detail;

    public SyncApiException(HttpStatus status, String code, String detail) {
        super(detail);
        this.status = status;
        this.code = code;
        this.detail = detail;
    }

    public HttpStatus getStatus() {
        return status;
    }

    public String getCode() {
        return code;
    }

    /** PII-free, human-readable error message (FR-051). */
    public String getDetail() {
        return detail;
    }

}
