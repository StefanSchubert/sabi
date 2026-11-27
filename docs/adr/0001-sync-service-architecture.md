# ADR-0001: Sync-Service-Architektur (in-Backend, Change-Log + Cursor)

**Status:** Accepted (2026-11-27)
**Spec:** `specs/008-native-ios-client` (A4, FR-025…FR-032) · **Konstitution:** VII (Wartbarkeit)

## Kontext

Der iOS-Client ist offline-first: lokale SQLite-Datenbank, Outbox für ausstehende
Änderungen, Sync-Runden gegen das Backend. Das Projekt hat genau **eine**
Backend-Deployment (Docker Compose, Raspberry Pi/ARM) — es gibt keine
Multi-Region- oder Multi-Instance-Topologie (Spec A10/Q3).

Offene Frage: Wo und wie implementieren wir den Sync-Service?
Alternativen waren (a) separater Microservice mit eigener Datenbank,
(b) Message-Queue-basierte Event-Architektur, (c) klassischer Delta-Sync
im bestehenden Backend.

## Entscheidung

Der Sync-Service läuft **in** dem bestehenden `sabi-server` (Paket
`de.bluewhale.sabi.services.sync`) und nutzt die **gleiche Datenbank** wie der
REST-Stack:

1. **Change-Log:** Jede domänenrelevante Änderung (Insert/Update/Delete) wird
   transaktional in eine Change-Log-Tabelle geschrieben
   (`ChangeLogWriter`, angestoßen über `DomainChangeObserver`). Der Log ist die
   einzige Quelle für „was hat sich seit Cursor C geändert" — keine
   Wall-Clock-Abfragen über Altschemata.
2. **Cursors:** Pro Datenkategorie (Tank, Fish, Coral, …) führt der Client
   einen Checkpoint. `GET /changes?cursor=C` liefert die Änderungen seit C;
   der Cursor wird nur für **acknowledged** Änderungen vorgerückt
   (`SyncAckService`), nie optimistisch.
3. **Push:** `POST /push` nimmt Batches mit Idempotency-Key entgegen; jede
   Position erhält einen eigenen Status (success / validation-failed /
   conflict), damit Partial Failures keine erfolgreichen Items verlieren
   (FR-021, FR-029, FR-030).
4. **Backfill:** Bestehende Zeilen wurden per Flyway `V1_9_0_4` in den
   Change-Log übernommen (`ChangeLogBackfillService`), damit der erste Sync
   eines neuen Clients den vollständigen Bestand liefert.
5. **Tombstones:** Deletes erzeugen Tombstone-Records, die wie jede andere
   Änderung propagieren. Retention 180 Tage (konfigurierbar); ein Tombstone
   wird erst purged, wenn **alle** verlinkten Devices ihn acked haben
   (`TombstonePurgeService`).
6. **Protokoll-Endpunkte** (alle unter `/api/v1/sync`, nur versioniert —
   Sync ist ein neues Protokoll ohne Legacy-Vorgänger): `session`, `changes`,
   `push`, `status`, `ack`, `merge/candidates`, `merge/resolve`, `reference`.

## Konsequenzen

**Positiv:**
- Kein neuer Container, keine neue Zielplattform — Übertragbarkeit (Konstitution
  VIII) bleibt unangetastet; Deployment über das bestehende Compose-Setup.
- Eine Datenbank, ein Transaktionskontext: Change-Log und Domäne können nie
   divergieren (schreiben in derselben Transaktion).
- Cursor-basiertes Inkremental-Sync ist deterministisch testbar (SC-003).

**Negativ / Risiken:**
- Der `sabi-server`-Prozess trägt zusätzlich die Sync-Last; bei einer einzigen
  Instanz ist er zugleich Single Point of Failure für Offline-Sync.
  Akzeptiert, weil die Zielgröße (ein Aquarium-Haushalt pro Nutzer) klein ist.
- Der Change-Log wächst monoton; Cleanup läuft über die Tombstone-Purge und
  muss bei Schema-Migrationen mitgedacht werden.

**Abhängige ADRs:** 0002 (UUID-Identität — der Change-Log referenziert UUIDs),
0003 (Konfliktmodell — `merge/*`-Endpunkte), 0004 (Legacy-Koexistenz).
