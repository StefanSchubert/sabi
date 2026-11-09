/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.rest.controller.support;

import java.util.Arrays;
import java.util.Locale;
import java.util.Map;
import java.util.Optional;
import java.util.function.Function;
import java.util.stream.Collectors;

/**
 * Fixed whitelist of the 43 entity-backed domain tables that carry a M0 {@code uuid} column
 * (see {@code V1_9_0_1__addUuidColumns.sql}, spec 008-native-ios-client).
 *
 * <p>The two {@code @JoinTable}-managed tables ({@code fish_role_assignment},
 * {@code invertebrate_stock_ecological_roles}) are deliberately absent: they have no JPA
 * entity and no uuid column; the sync protocol addresses their rows via the parent
 * entity's UUID + child key.
 *
 * <p>This enum is the ONLY place from which a table name may be interpolated into SQL by
 * the dual-ID alias layer — every resolver call must go through it (SQL-injection guard).
 * A consistency test asserts that this list matches the migration exactly.
 */
public enum DualIdTable {

    AQUARIUM("aquarium"),
    AQUARIUM_DOSING("aquarium_dosing"),
    AQUARIUM_EVENT("aquarium_event"),
    AQUARIUM_MAINTENANCE("aquarium_maintenance"),
    AQUARIUM_MAINTENANCE_PROFILE("aquarium_maintenance_profile"),
    AQUARIUM_PHOTO("aquarium_photo"),
    CORAL_CATALOGUE("coral_catalogue"),
    CORAL_CATALOGUE_I18N("coral_catalogue_i18n"),
    CORAL_GROWTH_HISTORY("coral_growth_history"),
    CORAL_PHOTO("coral_photo"),
    CORAL_POLYP_CONDITION("coral_polyp_condition"),
    CORAL_STOCK("coral_stock"),
    FISH("fish"),
    FISH_CATALOGUE("fish_catalogue"),
    FISH_CATALOGUE_I18N("fish_catalogue_i18n"),
    FISH_PHOTO("fish_photo"),
    FISH_ROLE("fish_role"),
    FISH_SIZE_HISTORY("fish_size_history"),
    INVERTEBRATE_CATALOGUE("invertebrate_catalogue"),
    INVERTEBRATE_CATALOGUE_I18N("invertebrate_catalogue_i18n"),
    INVERTEBRATE_PHOTO("invertebrate_photo"),
    INVERTEBRATE_STOCK("invertebrate_stock"),
    INVERTEBRATE_WATER_SENSITIVITY("invertebrate_water_sensitivity"),
    LOCALIZED_FISH_ROLE("localized_fish_role"),
    LOCALIZED_MOTD("localized_motd"),
    LOCALIZED_PARAMETER("localized_parameter"),
    LOCALIZED_PLAGUE("localized_plague"),
    LOCALIZED_PLAGUE_STATUS("localized_plague_status"),
    LOCALIZED_UNIT("localized_unit"),
    MEASUREMENT("measurement"),
    MOTD("motd"),
    OIDC_PROVIDER_LINK("oidc_provider_link"),
    PARAMETER("parameter"),
    PLAGUE("plague"),
    PLAGUE_RECORD("plague_record"),
    PLAGUE_STATUS("plague_status"),
    PUBLIC_REPORT_LINK("public_report_link"),
    REMEDY("remedy"),
    REMINDER_DELIVERY_RECORD("reminder_delivery_record"),
    TREATMENT("treatment"),
    UNIT("unit"),
    USER_MEASUREMENT_REMINDER("user_measurement_reminder"),
    USERS("users");

    private static final Map<String, DualIdTable> BY_NAME =
            Arrays.stream(values()).collect(Collectors.toUnmodifiableMap(t -> t.tableName, Function.identity()));

    private final String tableName;

    DualIdTable(String tableName) {
        this.tableName = tableName;
    }

    /**
     * The physical MariaDB table name (lowercase, no schema prefix).
     */
    public String tableName() {
        return tableName;
    }

    /**
     * Case-insensitive lookup by physical table name.
     */
    public static Optional<DualIdTable> fromTableName(String tableName) {
        return tableName == null
                ? Optional.empty()
                : Optional.ofNullable(BY_NAME.get(tableName.toLowerCase(Locale.ROOT)));
    }
}
