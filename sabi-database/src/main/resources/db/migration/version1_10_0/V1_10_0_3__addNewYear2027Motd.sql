/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

-- New Year 2027 greeting MOTD.
-- Visible from 2027-01-01 until the end of 2027-01-14: Motd.getValidModt treats
-- vanish_date as exclusive (shown while publishDate <= now AND vanishDate > now).
--
-- Explicit ids: motd/localized_motd were seeded once in V1_0_0_6 (motd ids 100-101,
-- localized_motd ids 100-102) and no application code path ever inserts into them
-- (MOTD is read-only at runtime, no admin GUI), so ids 102 / 103-107 are free.
-- uuid values follow the canonical UUIDv7 formula of V1_9_0_2 (timestamp
-- BASE_MS + id, SHA2 table:id for the rand bits) and thus stay in the same
-- deterministic space as the backfilled legacy rows.

INSERT INTO motd (id, uuid, publish_date, vanish_date, created_on, lastmod_on)
VALUES (102,
        LOWER(CONCAT(
                SUBSTRING(LPAD(HEX(1767225600000 + 102), 12, '0'), 1, 8), '-',
                SUBSTRING(LPAD(HEX(1767225600000 + 102), 12, '0'), 9, 4), '-',
                '7', SUBSTRING(SHA2(CONCAT('motd:102'), 256), 1, 3), '-',
                '8', SUBSTRING(SHA2(CONCAT('motd:102'), 256), 4, 3), '-',
                SUBSTRING(SHA2(CONCAT('motd:102'), 256), 7, 12))),
        '2027-01-01 00:00:00', '2027-01-15 00:00:00', DEFAULT, DEFAULT);

INSERT INTO localized_motd (id, uuid, motd_id, text, language, created_on, lastmod_on)
VALUES (103,
        LOWER(CONCAT(
                SUBSTRING(LPAD(HEX(1767225600000 + 103), 12, '0'), 1, 8), '-',
                SUBSTRING(LPAD(HEX(1767225600000 + 103), 12, '0'), 9, 4), '-',
                '7', SUBSTRING(SHA2(CONCAT('localized_motd:103'), 256), 1, 3), '-',
                '8', SUBSTRING(SHA2(CONCAT('localized_motd:103'), 256), 4, 3), '-',
                SUBSTRING(SHA2(CONCAT('localized_motd:103'), 256), 7, 12))),
        102, 'Frohes Neues Jahr 2027! Das Sabi-Team wünscht dir ein glückliches und gesundes Jahr – für dich und dein Aquarium.', 'de', DEFAULT, DEFAULT);

INSERT INTO localized_motd (id, uuid, motd_id, text, language, created_on, lastmod_on)
VALUES (104,
        LOWER(CONCAT(
                SUBSTRING(LPAD(HEX(1767225600000 + 104), 12, '0'), 1, 8), '-',
                SUBSTRING(LPAD(HEX(1767225600000 + 104), 12, '0'), 9, 4), '-',
                '7', SUBSTRING(SHA2(CONCAT('localized_motd:104'), 256), 1, 3), '-',
                '8', SUBSTRING(SHA2(CONCAT('localized_motd:104'), 256), 4, 3), '-',
                SUBSTRING(SHA2(CONCAT('localized_motd:104'), 256), 7, 12))),
        102, 'Happy New Year 2027! The Sabi team wishes you a happy and healthy year – for you and your aquarium.', 'en', DEFAULT, DEFAULT);

INSERT INTO localized_motd (id, uuid, motd_id, text, language, created_on, lastmod_on)
VALUES (105,
        LOWER(CONCAT(
                SUBSTRING(LPAD(HEX(1767225600000 + 105), 12, '0'), 1, 8), '-',
                SUBSTRING(LPAD(HEX(1767225600000 + 105), 12, '0'), 9, 4), '-',
                '7', SUBSTRING(SHA2(CONCAT('localized_motd:105'), 256), 1, 3), '-',
                '8', SUBSTRING(SHA2(CONCAT('localized_motd:105'), 256), 4, 3), '-',
                SUBSTRING(SHA2(CONCAT('localized_motd:105'), 256), 7, 12))),
        102, '¡Feliz Año Nuevo 2027! El equipo de Sabi te desea un año feliz y saludable – para ti y tu acuario.', 'es', DEFAULT, DEFAULT);

INSERT INTO localized_motd (id, uuid, motd_id, text, language, created_on, lastmod_on)
VALUES (106,
        LOWER(CONCAT(
                SUBSTRING(LPAD(HEX(1767225600000 + 106), 12, '0'), 1, 8), '-',
                SUBSTRING(LPAD(HEX(1767225600000 + 106), 12, '0'), 9, 4), '-',
                '7', SUBSTRING(SHA2(CONCAT('localized_motd:106'), 256), 1, 3), '-',
                '8', SUBSTRING(SHA2(CONCAT('localized_motd:106'), 256), 4, 3), '-',
                SUBSTRING(SHA2(CONCAT('localized_motd:106'), 256), 7, 12))),
        102, 'Bonne et heureuse année 2027 ! L''équipe de Sabi te souhaite une année heureuse et en bonne santé – pour toi et ton aquarium.', 'fr', DEFAULT, DEFAULT);

INSERT INTO localized_motd (id, uuid, motd_id, text, language, created_on, lastmod_on)
VALUES (107,
        LOWER(CONCAT(
                SUBSTRING(LPAD(HEX(1767225600000 + 107), 12, '0'), 1, 8), '-',
                SUBSTRING(LPAD(HEX(1767225600000 + 107), 12, '0'), 9, 4), '-',
                '7', SUBSTRING(SHA2(CONCAT('localized_motd:107'), 256), 1, 3), '-',
                '8', SUBSTRING(SHA2(CONCAT('localized_motd:107'), 256), 4, 3), '-',
                SUBSTRING(SHA2(CONCAT('localized_motd:107'), 256), 7, 12))),
        102, 'Buon Anno Nuovo 2027! Il team di Sabi ti augura un anno felice e in buona salute – per te e il tuo acquario.', 'it', DEFAULT, DEFAULT);
