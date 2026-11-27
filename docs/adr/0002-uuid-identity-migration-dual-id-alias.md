# ADR-0002: UUID-Identität & dual-ID-Alias-Layer

**Status:** Accepted (2026-11-27)
**Spec:** `specs/008-native-ios-client` (A4, FR-025) · **Konstitution:** VII

## Kontext

Offline-first erfordert stabile Identifikatoren, die auf dem Client erzeugt
werden können und nie umgeschrieben werden (FR-025). Die bestehenden ~45 JPA-Entitäten
nutzen numerische Auto-Inkremente-PKs, die (a) nicht client-seitig generierbar sind
und (b) bei paralleler Offline-Erzeugung kollidieren würden.

Zugleich darf der bestehende Webclient (PrimeFaces/JSF) **nicht** angefasst werden:
alle unversionierten Routen bleiben byte-kompatibel (SC-006).

Alternativen: (a) numerische IDs beibehalten + Client-Registry für ID-Vorbezug,
(b) UUIDs als **kanonische** Identität mit Alias-Layer für die Legacy-Routen,
(c) harter Cutover (Breaking Change).

## Entscheidung

**UUIDv7 als kanonische Identität, Dual-ID-Alias-Layer während der Migrationsphase:**

1. **Schema (Flyway, `sabi-database`):** `V1_9_0_1` legt auf allen Domänen-Tabellen
   eine `uuid`-Spalte mit UNIQUE-Index an; `V1_9_0_2` befüllt sie **deterministisch**
   (UUIDv7-Layout, RFC 9562; Hash-Eingabe enthält Tabellenname + PK → eindeutig
   über Tabellen hinweg, idempotent via `WHERE uuid IS NULL`). Determinismus ist
   entscheidend: ein zweiter Lauf (e.g. nach Restore) erzeugt dieselben UUIDs.
2. **Kanonisch:** Die versionierte API (`/api/v1/…`) und der Sync-Service
   operieren **ausschließlich** auf UUIDs. Offline erstellte Records erhalten
   client-generierte UUIDv7, die ab der Erstellung gültig sind — **keine
   ID-Umsetzung beim Upload** (FR-025).
3. **Alias-Layer:** `DualIdAliasResolver` (request-scoped, CGLIB-Proxy) übersetzt
   zwischen den beiden ID-Räumen. `DualIds.requirePk(resolver, table, id)` ist
   der einzige Einstiegspunkt in den Controller:
   - numerische Ziffern → **Fast Path ohne DB-Roundtrip** (SC-006),
   - UUIDv7 (dashed/dashless, case-insensitiv) → Lookup über den UNIQUE-Index,
   - malformed → `MalformedIdException` (400), unbekannte UUID →
       `UnknownEntityException` (404).
4. **Whitelist:** `DualIdTable` ist eine geschlossene Whitelist (~43 Tabellen);
   nur deren Werte werden in SQL interpoliert (Injections-Guard). Neue Tabellentypen
   müssen explizit ergänzt werden.

## Konsequenzen

**Positiv:**
- Offline-Erzeugung ohne Koordinationsproblem; kein ID-Registry-Service.
- Webclient läuft unverändert weiter (SC-006), numerische Fast Path ohne
  zusätzlichen DB-Zugriff.
- UUIDv7 ist zeitlich sortierbar → Change-Log-Reihenfolge bleibt nachvollziehbar.

**Negativ / Risiken:**
- Jede Legacy-Routen-Aufrufung trägt die String-Konvertierung (vernachlässigbar
  gegenüber dem DB-Zugriff).
- Zwei ID-Räume während der Migrationsphase — Entwickler müssen wissen, dass
  `/api/v1/*` UUIDs erwartet und Legacy numeric. Gedeckelt durch die getrennten
  OpenAPI-Dokumente (ADR-0004) und den zentralen `DualIds.requirePk`-Aufruf.
- Der Alias-Layer ist endgültig verdrahtet: nach dem Sunset (ADR-0004) kann er
  mit den Legacy-Routen entfallen.

**Abhängige ADRs:** 0001 (Change-Log referenziert UUIDs), 0003 (Konflikt-Erkennung
per stabilem Identität), 0004 (Koexistenz der Routen).
