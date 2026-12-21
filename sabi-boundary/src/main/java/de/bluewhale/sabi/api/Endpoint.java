/*
 * Copyright (c) 2022 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.api;

/**
 * Listing of API-Endpoints provided by Sabi-Backend
 *
 * @author Stefan Schubert
 */
public enum Endpoint {
    // requires complete path after root context, as this one is also used by HttpSecurityConfig
    LOGIN("/api/auth/login"),
    REGISTER("/api/auth/register"),
    PW_RESET_REQUEST("/api/auth/req_pwd_reset"),
    PW_RESET("/api/auth/pwd_reset"),
    PARTICIPANT_STATS("/api/stats/participants"),
    HEALTH_STATS("/api/stats/healthcheck"),
    TANK_STATS("/api/stats/tanks"),
    MEASUREMENT_STATS("/api/stats/measurements"),
    MEASUREMENTS("/api/measurement"),
    PLAGUE_STATS("/api/stats/plagues"),
    IOT_API("/api/aquarium_iot"),
    TANKS("/api/tank"),
    UNITS("/api/units"),
    USER_PROFILE("/api/userprofile"),
    USER_PROFILE_EXPORT("/api/userprofile/export"),
    PLAGUE_CENTER_SERVICE("/api/plagues"),
    OIDC_GOOGLE_AUTH("/api/auth/oidc/google"),
    PASSKEY_AUTH("/api/auth/passkey"),
    // 002-fish-stock-catalogue
    FISH_STOCK("/api/fish"),
    FISH_CATALOGUE("/api/fish/catalogue"),
    FISH_CATALOGUE_ADMIN("/api/admin/fish/catalogue"),
    FISH_ROLES("/api/fish/roles"),
    // Public HouseReef report (social feature)
    PUBLIC_REPORT("/api/public/report"),
    REPORT_LINK("/api/report/link"),
    // 004-aquarium-events (shares base path with TankController)
    TANK_EVENTS("/api/tank"),
    // 005-coral-stock
    CORAL_STOCK("/api/coral"),
    CORAL_CATALOGUE("/api/coral/catalogue"),
    CORAL_CATALOGUE_ADMIN("/api/admin/coral/catalogue"),
    // 006-invertebrate-tracking
    INVERTEBRATE_STOCK("/api/invertebrate"),
    INVERTEBRATE_CATALOGUE("/api/invertebrate-catalogue"),
    INVERTEBRATE_CATALOGUE_ADMIN("/api/admin/invertebrate-catalogue");

// ------------------------------ FIELDS ------------------------------

    private String path;

// --------------------------- CONSTRUCTORS ---------------------------

    Endpoint(String pPath) {
        this.path = pPath;
    }

// --------------------- GETTER / SETTER METHODS ---------------------

    public String getPath() {
        return this.path;
    }

// ------------------------ CANONICAL METHODS ------------------------

    @Override
    public String toString() {
        return path;
    }
}
