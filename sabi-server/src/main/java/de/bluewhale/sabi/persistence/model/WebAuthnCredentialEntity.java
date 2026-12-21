/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.persistence.model;

import jakarta.persistence.*;
import lombok.Data;
import lombok.EqualsAndHashCode;

/**
 * JPA Entity holding a user's registered passkey (WebAuthn credential).
 * At most one row per user (unique FK user_id); the DB cascade (ON DELETE CASCADE)
 * removes the row on account deletion (GDPR).
 *
 * @author Stefan Schubert
 */
@Table(name = "webauthn_credential", schema = "sabi")
@Entity
@Data
@EqualsAndHashCode(exclude = {"user"}, callSuper = false)
public class WebAuthnCredentialEntity extends Auditable {

    @Id
    @GeneratedValue(strategy = GenerationType.IDENTITY)
    @Column(name = "id", nullable = false, insertable = true, updatable = true, length = 20, precision = 0)
    private Long id;

    /**
     * Owner-side of the relationship: FK → users.id (ON DELETE CASCADE, one passkey per user).
     */
    @OneToOne(fetch = FetchType.LAZY)
    @JoinColumn(name = "user_id", nullable = false, unique = true)
    private UserEntity user;

    /**
     * WebAuthn credential id as raw bytes (transferred base64url-encoded in the API).
     */
    @Lob
    @Basic
    @Column(name = "credential_id", nullable = false)
    private byte[] credentialId;

    /**
     * COSE public key of the authenticator, X.509 encoded (java.security.PublicKey#getEncoded).
     */
    @Lob
    @Basic
    @Column(name = "public_key", nullable = false)
    private byte[] publicKey;

    /**
     * COSE algorithm identifier of the stored key, e.g. ES256 / RS256.
     * Used to re-create the webauthn4j COSEKey for signature verification.
     */
    @Basic
    @Column(name = "key_algorithm", nullable = false, length = 16)
    private String keyAlgorithm;

    /**
     * Last seen authenticator signature counter. On each successful login the value
     * must be greater than this one (cloned-authenticator detection); it is then updated.
     */
    @Basic
    @Column(name = "sign_count", nullable = false)
    private long signCount;

}
