/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.configs;

import de.bluewhale.sabi.rest.controller.support.MalformedIdException;
import de.bluewhale.sabi.rest.controller.support.UnknownEntityException;
import org.springframework.http.HttpStatus;
import org.springframework.http.ResponseEntity;
import org.springframework.web.bind.annotation.ExceptionHandler;
import org.springframework.web.bind.annotation.RestControllerAdvice;

/**
 * Maps the dual-ID alias layer exceptions (M6 versioning, spec 008-native-ios-client
 * T084) to their HTTP status codes:
 *
 * <ul>
 *   <li>{@link MalformedIdException} → 400 BAD REQUEST. This reproduces the
 *       pre-M6 behavior where a non-numeric value in an {@code @PathVariable Long}
 *       already produced a 400 — legacy clients see no change (SC-006).</li>
 *   <li>{@link UnknownEntityException} → 404 NOT FOUND. A UUID that no row carries
 *       means "no such entity" (numeric IDs never raise this).</li>
 * </ul>
 */
@RestControllerAdvice
public class ApiVersioningExceptionHandler {

    @ExceptionHandler(MalformedIdException.class)
    public ResponseEntity<String> handleMalformedId(MalformedIdException ex) {
        return new ResponseEntity<>(ex.getMessage(), HttpStatus.BAD_REQUEST);
    }

    @ExceptionHandler(UnknownEntityException.class)
    public ResponseEntity<String> handleUnknownEntity(UnknownEntityException ex) {
        return new ResponseEntity<>(ex.getMessage(), HttpStatus.NOT_FOUND);
    }
}
