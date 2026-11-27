/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.rest.controller;

import de.bluewhale.sabi.model.PublicReefReportTo;
import de.bluewhale.sabi.model.PublicReportLinkTo;
import de.bluewhale.sabi.rest.controller.support.DualIdAliasResolver;
import de.bluewhale.sabi.rest.controller.support.DualIds;
import de.bluewhale.sabi.rest.controller.support.DualIdTable;
import de.bluewhale.sabi.services.PublicReportService;
import io.swagger.v3.oas.annotations.Operation;
import io.swagger.v3.oas.annotations.responses.ApiResponse;
import io.swagger.v3.oas.annotations.responses.ApiResponses;
import lombok.extern.slf4j.Slf4j;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.http.HttpStatus;
import org.springframework.http.MediaType;
import org.springframework.http.ResponseEntity;
import org.springframework.web.bind.annotation.*;

import java.security.Principal;
import java.time.LocalDateTime;

import static de.bluewhale.sabi.api.HttpHeader.AUTH_TOKEN;

/**
 * REST controller for public HouseReef report share links.
 *
 * Public endpoint (no auth): GET /api/public/report/{token}
 * Auth-protected endpoints:
 *   GET    /api/report/link/{aquariumId}  – get current link for a tank
 *   POST   /api/report/link/{aquariumId}  – create / replace link
 *   DELETE /api/report/link/{aquariumId}  – delete link
 *
 * @author Stefan Schubert
 */
@RestController
@Slf4j
public class PublicReportController {

    @Autowired
    PublicReportService publicReportService;

    @Autowired
    DualIdAliasResolver dualIdAliasResolver;

    // ---- Public endpoint (no authentication required) ----

    @Operation(summary = "Fetch the public HouseReef report for the given share token.")
    @ApiResponses({
            @ApiResponse(responseCode = "200", description = "Report returned. Check linkExpired flag."),
            @ApiResponse(responseCode = "404", description = "Token unknown.")
    })
    @GetMapping(value = "/api/public/report/{token}", produces = MediaType.APPLICATION_JSON_VALUE)
    public ResponseEntity<PublicReefReportTo> getReport(
            @PathVariable("token") String token,
            @RequestParam(value = "lang", defaultValue = "en") String lang) {
        log.debug("GET /api/public/report/{}", token);
        PublicReefReportTo report = publicReportService.getReport(token, lang);
        return ResponseEntity.ok(report);
    }

    // ---- Authenticated endpoints for link management ----

    @Operation(summary = "Get the active public share link for the given aquarium.")
    @ApiResponses({
            @ApiResponse(responseCode = "200", description = "Link returned."),
            @ApiResponse(responseCode = "204", description = "No active link for this aquarium."),
            @ApiResponse(responseCode = "401", description = "Unauthorized.")
    })
    @GetMapping(value = {"/api/report/link/{aquariumId}", "/api/v1/report/link/{aquariumId}"}, produces = MediaType.APPLICATION_JSON_VALUE)
    public ResponseEntity<PublicReportLinkTo> getLinkForTank(
            @PathVariable String aquariumId,
            @RequestHeader(name = AUTH_TOKEN, required = true) String token,
            Principal principal) {
        long pk = DualIds.requirePk(dualIdAliasResolver, DualIdTable.AQUARIUM, aquariumId);
        log.debug("GET /api/report/link/{} for {}", aquariumId, principal.getName());
        PublicReportLinkTo link = publicReportService.getLinkForTank(pk, principal.getName());
        if (link == null) {
            return ResponseEntity.noContent().build();
        }
        return ResponseEntity.ok(link);
    }

    @Operation(summary = "Create or replace the public share link for the given aquarium.")
    @ApiResponses({
            @ApiResponse(responseCode = "201", description = "Link created/replaced."),
            @ApiResponse(responseCode = "403", description = "Aquarium does not belong to requesting user."),
            @ApiResponse(responseCode = "401", description = "Unauthorized.")
    })
    @PostMapping(value = {"/api/report/link/{aquariumId}", "/api/v1/report/link/{aquariumId}"}, produces = MediaType.APPLICATION_JSON_VALUE)
    public ResponseEntity<PublicReportLinkTo> createOrReplaceLink(
            @PathVariable String aquariumId,
            @RequestParam(value = "validUntil", required = false) String validUntilStr,
            @RequestHeader(name = AUTH_TOKEN, required = true) String token,
            Principal principal) {
        long pk = DualIds.requirePk(dualIdAliasResolver, DualIdTable.AQUARIUM, aquariumId);
        log.debug("POST /api/report/link/{} for {}", aquariumId, principal.getName());
        LocalDateTime validUntil = null;
        if (validUntilStr != null && !validUntilStr.isBlank()) {
            try {
                validUntil = LocalDateTime.parse(validUntilStr);
            } catch (Exception e) {
                log.warn("Invalid validUntil value '{}': {}", validUntilStr, e.getMessage());
            }
        }
        PublicReportLinkTo link = publicReportService.createOrReplaceLink(pk, validUntil, principal.getName());
        if (link == null) {
            return ResponseEntity.status(HttpStatus.FORBIDDEN).build();
        }
        return ResponseEntity.status(HttpStatus.CREATED).body(link);
    }

    @Operation(summary = "Delete the public share link for the given aquarium.")
    @ApiResponses({
            @ApiResponse(responseCode = "204", description = "Link deleted."),
            @ApiResponse(responseCode = "401", description = "Unauthorized.")
    })
    @DeleteMapping(value = {"/api/report/link/{aquariumId}", "/api/v1/report/link/{aquariumId}"})
    public ResponseEntity<Void> deleteLink(
            @PathVariable String aquariumId,
            @RequestHeader(name = AUTH_TOKEN, required = true) String token,
            Principal principal) {
        long pk = DualIds.requirePk(dualIdAliasResolver, DualIdTable.AQUARIUM, aquariumId);
        log.debug("DELETE /api/report/link/{} for {}", aquariumId, principal.getName());
        publicReportService.deleteLink(pk, principal.getName());
        return ResponseEntity.noContent().build();
    }

    // ---- Public photo endpoints (no authentication, validated by share token) ----

    @Operation(summary = "Returns the aquarium photo for a valid share token.")
    @GetMapping(value = "/api/public/report/{token}/photo")
    public ResponseEntity<byte[]> getAquariumPhoto(@PathVariable("token") String token) {
        log.debug("GET /api/public/report/{}/photo", token);
        byte[] bytes = publicReportService.getAquariumPhotoBytes(token);
        if (bytes.length == 0) {
            return ResponseEntity.notFound().build();
        }
        return ResponseEntity.ok()
                .contentType(MediaType.IMAGE_JPEG)
                .body(bytes);
    }

    @Operation(summary = "Returns a fish photo for a valid share token.")
    @GetMapping(value = "/api/public/report/{token}/fish/{fishId}/photo")
    public ResponseEntity<byte[]> getFishPhoto(
            @PathVariable("token") String token,
            @PathVariable("fishId") Long fishId) {
        log.debug("GET /api/public/report/{}/fish/{}/photo", token, fishId);
        byte[] bytes = publicReportService.getFishPhotoBytes(token, fishId);
        if (bytes.length == 0) {
            return ResponseEntity.notFound().build();
        }
        return ResponseEntity.ok()
                .contentType(MediaType.IMAGE_JPEG)
                .body(bytes);
    }

    @Operation(summary = "Returns a coral photo for a valid share token.")
    @GetMapping(value = "/api/public/report/{token}/coral/{coralId}/photo")
    public ResponseEntity<byte[]> getCoralPhoto(
            @PathVariable("token") String token,
            @PathVariable("coralId") Long coralId) {
        log.debug("GET /api/public/report/{}/coral/{}/photo", token, coralId);
        byte[] bytes = publicReportService.getCoralPhotoBytes(token, coralId);
        if (bytes.length == 0) {
            return ResponseEntity.notFound().build();
        }
        return ResponseEntity.ok()
                .contentType(MediaType.IMAGE_JPEG)
                .body(bytes);
    }

    @Operation(summary = "Returns an invertebrate photo for a valid share token.")
    @GetMapping(value = "/api/public/report/{token}/invertebrate/{invertebrateId}/photo")
    public ResponseEntity<byte[]> getInvertebratePhoto(
            @PathVariable("token") String token,
            @PathVariable("invertebrateId") Long invertebrateId) {
        log.debug("GET /api/public/report/{}/invertebrate/{}/photo", token, invertebrateId);
        byte[] bytes = publicReportService.getInvertebratePhotoBytes(token, invertebrateId);
        if (bytes.length == 0) {
            return ResponseEntity.notFound().build();
        }
        return ResponseEntity.ok()
                .contentType(MediaType.IMAGE_JPEG)
                .body(bytes);
    }

    // ---- 004-aquarium-events: include-events flag management ----

    @Operation(summary = "Set or clear the includeEvents flag for the active report link of the given aquarium.")
    @ApiResponses({
        @ApiResponse(responseCode = "200", description = "Flag updated."),
        @ApiResponse(responseCode = "403", description = "Aquarium does not belong to user or no link exists."),
        @ApiResponse(responseCode = "401", description = "Unauthorized.")
    })
    @PutMapping(value = {"/api/report/link/{aquariumId}/include-events", "/api/v1/report/link/{aquariumId}/include-events"})
    public ResponseEntity<Void> updateIncludeEvents(
            @PathVariable String aquariumId,
            @RequestParam(value = "includeEvents") boolean includeEvents,
            @RequestHeader(name = AUTH_TOKEN, required = true) String token,
            Principal principal) {
        long pk = DualIds.requirePk(dualIdAliasResolver, DualIdTable.AQUARIUM, aquariumId);
        log.debug("PUT /api/report/link/{}/include-events?includeEvents={} for user_id=?", aquariumId, includeEvents);
        boolean success = publicReportService.updateIncludeEvents(pk, includeEvents, principal.getName());
        return success ? ResponseEntity.ok().build() : ResponseEntity.status(HttpStatus.FORBIDDEN).build();
    }

    // ---- 005-coral-stock: include-corals flag management ----

    @Operation(summary = "Set or clear the includeCorals flag for the active report link of the given aquarium.")
    @ApiResponses({
        @ApiResponse(responseCode = "200", description = "Flag updated."),
        @ApiResponse(responseCode = "403", description = "Aquarium does not belong to user or no link exists."),
        @ApiResponse(responseCode = "401", description = "Unauthorized.")
    })
    @PutMapping(value = {"/api/report/link/{aquariumId}/include-corals", "/api/v1/report/link/{aquariumId}/include-corals"})
    public ResponseEntity<Void> updateIncludeCorals(
            @PathVariable String aquariumId,
            @RequestParam(value = "includeCorals") boolean includeCorals,
            @RequestHeader(name = AUTH_TOKEN, required = true) String token,
            Principal principal) {
        long pk = DualIds.requirePk(dualIdAliasResolver, DualIdTable.AQUARIUM, aquariumId);
        log.debug("PUT /api/report/link/{}/include-corals?includeCorals={} for user_id=?", aquariumId, includeCorals);
        boolean success = publicReportService.updateIncludeCorals(pk, includeCorals, principal.getName());
        return success ? ResponseEntity.ok().build() : ResponseEntity.status(HttpStatus.FORBIDDEN).build();
    }

    // ---- 006-invertebrate-tracking: include-invertebrates flag management ----

    @Operation(summary = "Set or clear the includeInvertebrates flag for the active report link of the given aquarium.")
    @ApiResponses({
        @ApiResponse(responseCode = "200", description = "Flag updated."),
        @ApiResponse(responseCode = "403", description = "Aquarium does not belong to user or no link exists."),
        @ApiResponse(responseCode = "401", description = "Unauthorized.")
    })
    @PutMapping(value = {"/api/report/link/{aquariumId}/include-invertebrates", "/api/v1/report/link/{aquariumId}/include-invertebrates"})
    public ResponseEntity<Void> updateIncludeInvertebrates(
            @PathVariable String aquariumId,
            @RequestParam(value = "includeInvertebrates") boolean includeInvertebrates,
            @RequestHeader(name = AUTH_TOKEN, required = true) String token,
            Principal principal) {
        long pk = DualIds.requirePk(dualIdAliasResolver, DualIdTable.AQUARIUM, aquariumId);
        log.debug("PUT /api/report/link/{}/include-invertebrates?includeInvertebrates={} for user_id=?", aquariumId, includeInvertebrates);
        boolean success = publicReportService.updateIncludeInvertebrates(pk, includeInvertebrates, principal.getName());
        return success ? ResponseEntity.ok().build() : ResponseEntity.status(HttpStatus.FORBIDDEN).build();
    }

    @Operation(summary = "Set or clear the includeFish flag for the active report link of the given aquarium.")
    @ApiResponses({
        @ApiResponse(responseCode = "200", description = "Flag updated."),
        @ApiResponse(responseCode = "403", description = "Aquarium does not belong to user or no link exists."),
        @ApiResponse(responseCode = "401", description = "Unauthorized.")
    })
    @PutMapping(value = {"/api/report/link/{aquariumId}/include-fish", "/api/v1/report/link/{aquariumId}/include-fish"})
    public ResponseEntity<Void> updateIncludeFish(
            @PathVariable String aquariumId,
            @RequestParam(value = "includeFish") boolean includeFish,
            @RequestHeader(name = AUTH_TOKEN, required = true) String token,
            Principal principal) {
        long pk = DualIds.requirePk(dualIdAliasResolver, DualIdTable.AQUARIUM, aquariumId);
        log.debug("PUT /api/report/link/{}/include-fish?includeFish={} for user_id=?", aquariumId, includeFish);
        boolean success = publicReportService.updateIncludeFish(pk, includeFish, principal.getName());
        return success ? ResponseEntity.ok().build() : ResponseEntity.status(HttpStatus.FORBIDDEN).build();
    }
}
