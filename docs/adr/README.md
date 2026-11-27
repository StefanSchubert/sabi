# Architecture Decision Records (ADRs)

Signifikante Architekturentscheidungen des SABI-Projekts, dokumentiert gemäß
Konstitution VII (Wartbarkeit). Die ADRs sind die kanonische Quelle im Repository;
das Projekt-Wiki (arc42) spiegelt sie.

**Format:** `NNNN-kurz-beschreibender-titel.md` — Status, Kontext, Entscheidung,
Konsequenzen. ADRs werden nach einer Entscheidung nicht mehr geändert;
überholte Entscheidungen werden durch eine neue ADR ersetzt (Status: Superseded).

## Index

| # | Titel | Status |
|---|-------|--------|
| [0001](0001-sync-service-architecture.md) | Sync-Service-Architektur (in-Backend, Change-Log + Cursor) | Accepted 2026-11-27 |
| [0002](0002-uuid-identity-migration-dual-id-alias.md) | UUID-Identität & dual-ID-Alias-Layer | Accepted 2026-11-27 |
| [0003](0003-sync-conflict-model.md) | Sync-Konfliktmodell (C1/C2/C3, kein universelles LWW) | Accepted 2026-11-27 |
| [0004](0004-legacy-route-coexistence.md) | Legacy-Routen-Koexistenz (Dual-Registration + Deprecation-Signalling) | Accepted 2026-11-27 |

Alle vier ADRs stammen aus dem Feature `specs/008-native-ios-client`
(T086, Milestone M6) und dokumentieren die in der Spec unter A4–A6
vorgeschlagenen, hier finalisierten Entscheidungen.
