/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.persistence.model;

import lombok.AllArgsConstructor;
import lombok.Data;
import lombok.NoArgsConstructor;

import java.io.Serializable;

/**
 * Composite primary key of {@link SyncDeviceLinkEntity}: one row per (user, device)
 * (spec 008-native-ios-client, data-model.md §2).
 */
@Data
@NoArgsConstructor
@AllArgsConstructor
public class SyncDeviceLinkId implements Serializable {

    private Long userId;

    private String deviceId;

}
