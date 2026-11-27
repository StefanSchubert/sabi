/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.rest.controller;

import de.bluewhale.sabi.exception.Message;
import de.bluewhale.sabi.model.DosingSuggestionsTo;
import de.bluewhale.sabi.model.DosingTo;
import de.bluewhale.sabi.model.ResultTo;
import de.bluewhale.sabi.rest.controller.support.DualIdAliasResolver;
import de.bluewhale.sabi.rest.controller.support.DualIds;
import de.bluewhale.sabi.rest.controller.support.DualIdTable;
import de.bluewhale.sabi.services.DosingService;
import io.swagger.v3.oas.annotations.Operation;
import io.swagger.v3.oas.annotations.responses.ApiResponse;
import io.swagger.v3.oas.annotations.responses.ApiResponses;
import jakarta.validation.Valid;
import org.springframework.http.HttpStatus;
import org.springframework.http.MediaType;
import org.springframework.http.ResponseEntity;
import org.springframework.orm.ObjectOptimisticLockingFailureException;
import org.springframework.web.bind.annotation.DeleteMapping;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.PostMapping;
import org.springframework.web.bind.annotation.PutMapping;
import org.springframework.web.bind.annotation.RequestBody;
import org.springframework.web.bind.annotation.RequestHeader;
import org.springframework.web.bind.annotation.RequestMapping;
import org.springframework.web.bind.annotation.RestController;
import org.springframework.web.context.annotation.RequestScope;

import java.security.Principal;
import java.util.List;

import static de.bluewhale.sabi.api.HttpHeader.AUTH_TOKEN;

/**
 * REST controller for standalone manual and automated dosing records.
 */
@RestController
@RequestScope
@RequestMapping({"api/tank", "api/v1/tank"})
public class DosingController {

    private final DosingService dosingService;
    private final DualIdAliasResolver dualIdAliasResolver;

    public DosingController(DosingService dosingService, DualIdAliasResolver dualIdAliasResolver) {
        this.dosingService = dosingService;
        this.dualIdAliasResolver = dualIdAliasResolver;
    }

    @Operation(summary = "List dosing records for a tank, newest first.")
    @ApiResponses({
            @ApiResponse(responseCode = "200", description = "Dosing records returned."),
            @ApiResponse(responseCode = "401", description = "Unauthorized.")
    })
    @GetMapping(value = "/{tankId}/dosings", produces = MediaType.APPLICATION_JSON_VALUE)
    public ResponseEntity<List<DosingTo>> listDosings(
            @RequestHeader(name = AUTH_TOKEN, required = true) String token,
            @PathVariable String tankId, Principal principal) {
        long pk = DualIds.requirePk(dualIdAliasResolver, DualIdTable.AQUARIUM, tankId);
        return ResponseEntity.ok(dosingService.listDosingsForTank(pk, principal.getName()));
    }

    @Operation(summary = "Distinct product names, categories and dosing methods the user has already recorded "
            + "(autocomplete suggestions for the dosing form).")
    @ApiResponses({
            @ApiResponse(responseCode = "200", description = "Suggestions returned.")
    })
    @GetMapping(value = "/dosing/suggestions", produces = MediaType.APPLICATION_JSON_VALUE)
    public ResponseEntity<DosingSuggestionsTo> getSuggestions(
            @RequestHeader(name = AUTH_TOKEN, required = true) String token, Principal principal) {
        return ResponseEntity.ok(dosingService.getSuggestions(principal.getName()));
    }

    @Operation(summary = "Create a standalone dosing record.")
    @ApiResponses({
            @ApiResponse(responseCode = "201", description = "Dosing record created."),
            @ApiResponse(responseCode = "400", description = "Invalid dosing payload."),
            @ApiResponse(responseCode = "403", description = "Aquarium does not belong to user.")
    })
    @PostMapping(value = "/{tankId}/dosings", consumes = MediaType.APPLICATION_JSON_VALUE,
            produces = MediaType.APPLICATION_JSON_VALUE)
    public ResponseEntity<DosingTo> createDosing(
            @RequestHeader(name = AUTH_TOKEN, required = true) String token,
            @PathVariable String tankId, @RequestBody @Valid DosingTo dosingTo, Principal principal) {
        long pk = DualIds.requirePk(dualIdAliasResolver, DualIdTable.AQUARIUM, tankId);
        ResultTo<DosingTo> result = dosingService.createDosing(pk, dosingTo, principal.getName());
        return errorOr(result, HttpStatus.CREATED);
    }

    @Operation(summary = "Update a standalone dosing record.")
    @ApiResponses({
            @ApiResponse(responseCode = "200", description = "Dosing record updated."),
            @ApiResponse(responseCode = "400", description = "Invalid dosing payload."),
            @ApiResponse(responseCode = "403", description = "Aquarium does not belong to user or record was not found."),
            @ApiResponse(responseCode = "409", description = "Optimistic locking conflict.")
    })
    @PutMapping(value = "/{tankId}/dosings/{dosingId}", consumes = MediaType.APPLICATION_JSON_VALUE,
            produces = MediaType.APPLICATION_JSON_VALUE)
    public ResponseEntity<DosingTo> updateDosing(
            @RequestHeader(name = AUTH_TOKEN, required = true) String token, @PathVariable String tankId,
            @PathVariable String dosingId, @RequestBody @Valid DosingTo dosingTo, Principal principal) {
        long pk = DualIds.requirePk(dualIdAliasResolver, DualIdTable.AQUARIUM, tankId);
        long dosingPk = DualIds.requirePk(dualIdAliasResolver, DualIdTable.AQUARIUM_DOSING, dosingId);
        try {
            ResultTo<DosingTo> result = dosingService.updateDosing(pk, dosingPk, dosingTo, principal.getName());
            return errorOr(result, HttpStatus.OK);
        } catch (ObjectOptimisticLockingFailureException e) {
            return ResponseEntity.status(HttpStatus.CONFLICT).build();
        }
    }

    @Operation(summary = "Delete a standalone dosing record.")
    @ApiResponses({
            @ApiResponse(responseCode = "200", description = "Dosing record deleted."),
            @ApiResponse(responseCode = "403", description = "Aquarium does not belong to user or record was not found.")
    })
    @DeleteMapping(value = "/{tankId}/dosings/{dosingId}")
    public ResponseEntity<Void> deleteDosing(
            @RequestHeader(name = AUTH_TOKEN, required = true) String token, @PathVariable String tankId,
            @PathVariable String dosingId, Principal principal) {
        long pk = DualIds.requirePk(dualIdAliasResolver, DualIdTable.AQUARIUM, tankId);
        long dosingPk = DualIds.requirePk(dualIdAliasResolver, DualIdTable.AQUARIUM_DOSING, dosingId);
        ResultTo<DosingTo> result = dosingService.deleteDosing(pk, dosingPk, principal.getName());
        if (Message.CATEGORY.ERROR.equals(result.getMessage().getType())) {
            return ResponseEntity.status(HttpStatus.FORBIDDEN).build();
        }
        return ResponseEntity.ok().build();
    }

    private ResponseEntity<DosingTo> errorOr(ResultTo<DosingTo> result, HttpStatus successStatus) {
        if (Message.CATEGORY.ERROR.equals(result.getMessage().getType())) {
            return ResponseEntity.status(HttpStatus.FORBIDDEN).build();
        }
        return ResponseEntity.status(successStatus).body(result.getValue());
    }
}
