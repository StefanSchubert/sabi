/*
 * Copyright (c) 2022 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.persistence.model;


import jakarta.persistence.Basic;
import jakarta.persistence.Column;
import jakarta.persistence.EntityListeners;
import jakarta.persistence.MappedSuperclass;
import jakarta.persistence.PrePersist;
import jakarta.persistence.Version;
import de.bluewhale.sabi.util.UuidV7;
import lombok.Getter;
import lombok.Setter;
import org.springframework.data.annotation.CreatedDate;
import org.springframework.data.annotation.LastModifiedDate;
import org.springframework.data.jpa.domain.support.AuditingEntityListener;

import java.time.LocalDateTime;


@MappedSuperclass
@EntityListeners(AuditingEntityListener.class)
@Getter
public abstract class Auditable {

    @CreatedDate
    @Basic
    @Column(name = "created_on", nullable = false, insertable = true, updatable = false)
    protected  LocalDateTime createdOn;

    @LastModifiedDate
    @Basic
    @Column(name = "lastmod_on", nullable = true, insertable = true, updatable = true)
    protected LocalDateTime lastmodOn;

    @Version
    @Column(name = "optlock", columnDefinition = "integer DEFAULT 0", nullable = false)
    private long optlock = 0L;

    /**
     * Canonical UUIDv7 identity (M0, spec 008-native-ios-client).
     * Existing rows were backfilled by migration V1_9_0_2; new rows get a UUIDv7
     * assigned in {@link #assignUuidIfAbsent()} unless the caller supplied one
     * (M2 sync push sets it before persisting).
     */
    @Basic
    @Column(name = "uuid", nullable = false, insertable = true, updatable = true)
    @Setter
    private String uuid;

    /**
     * JPA lifecycle callback (inherited by every entity extending this class):
     * assign a UUIDv7 on insert when none was provided. Idempotent — a value set
     * by the caller (e.g. an M2 sync push) is preserved.
     */
    @PrePersist
    void assignUuidIfAbsent() {
        if (uuid == null) {
            uuid = UuidV7.generate();
        }
    }

}
