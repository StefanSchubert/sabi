# Implementation Plan: Native iOS Client — Offline-First with Bidirectional Sabi Synchronization

**Branch**: `008-native-ios-client` | **Date**: 2026-11-07 | **Spec**: [spec.md](./spec.md)
**Input**: Feature specification from `/specs/008-native-ios-client/spec.md`

## Summary

A native iOS application that is an **independent, offline-first Sabi client**: a persistent local SQLite database is the primary source for all CRUD operations (no network ever required), while a background synchronization engine performs **bidirectional, incremental sync** with the existing Sabi backend. The backend gains a **dedicated, born-versioned synchronization service** inside the existing `sabi-server` deployment (`/api/v1/sync/…`) that is architecturally decoupled from the legacy CRUD endpoints, plus a **full UUID identity migration** (milestone M0) with a dual-ID alias layer so the existing webclient keeps working unchanged on its numeric-ID legacy routes. Three versioning axes — REST API version, sync protocol version, domain schema version — evolve independently. The portable export/recovery file reuses the existing AI-JSON format (`sabiSchemaVersion`, spec 001).

Technical approach (details in [research.md](./research.md)):
- **iOS app**: Swift 6 / SwiftUI, minimum iOS 18; GRDB.swift (SQLite, WAL) as local store with versioned forward-only migrations mirroring the canonical domain model; durable outbox in the same transaction as every local write; trigger-based background sync engine (no real-time push in v1).
- **Backend**: new sync component inside `sabi-server` (shared JWT/OIDC auth, MariaDB, Flyway, Micrometer→Prometheus); server-side change log with per-category cursors; tombstones with configurable retention (default 180 d); idempotency keys; per-item batch acknowledgement.
- **Identity**: UUIDs canonical in the versioned API and sync service; legacy numeric IDs remain as aliases on unversioned routes (M0, breaking Flyway migration + dual-ID alias layer).
- **Conflicts**: per-entity monotonic revision counters (no wall-clock reliance); three conflict classes — C1 additive (auto-merge), C2 concurrent modification and C3 delete-vs-edit (user-assisted, persisted until resolved); no universal last-write-wins.

## Technical Context

**Language/Version**: Swift 6 + SwiftUI (iOS app); Java 25 + Spring Boot 4 (backend sync component)
**Primary Dependencies**: GRDB.swift (SQLite driver + migration manager), Apple Keychain Services, URLSession; backend reuses existing stack (Spring Boot 4, EclipseLink/JPA, MariaDB 10.x, Flyway, springdoc-v2, Micrometer + Prometheus registry — already present in `sabi-server/pom.xml`)
**Storage**: Local: embedded SQLite (WAL mode) inside the app sandbox; Server: MariaDB 10.x (existing), schema evolution exclusively via Flyway
**Testing**: XCTest (unit + UI) for the app, ≥ 90 % coverage target for the sync engine; JUnit 5 for backend sync component; existing Playwright webclient regression suite must stay green (SC-006)
**Target Platform**: iOS 18+ (app); backend unchanged: Raspberry Pi/ARM + x86/AMD64 via existing Docker Compose
**Project Type**: mobile-app (new `sabi-ios/` Xcode project) + web-service component (sync service inside existing `sabi-server`)
**Performance Goals**: local operations < 100 ms perceived; initial sync ≤ 10,000 measurements in < 10 min on mobile broadband (SC-003); incremental sync of typical change volumes < 30 s; design ceiling 50,000 measurements/user for pagination/bulk/indexing
**Constraints**: fully offline-capable (core requirement); sync never blocks the UI; zero data loss on interruption/termination (SC-004); existing webclient 100 % compatible (SC-006, FR-042); no new backend deployment surface on ARM hardware; TLS for all auth/sync traffic
**Scale/Scope**: single backend deployment; ~45 JPA domain entities; 7 user stories (P1–P3); sync service covers tanks, livestock with history, measurements, events, dosing/maintenance, plague records, profile; reference data (units, parameters, catalogue) read-only

## Constitution Check

*GATE: Must pass before Phase 0 research. Re-check after Phase 1 design.*

| # | ISO 25010 Principle                               | Gate Question                                                       | Status |
|---|---------------------------------------------------|---------------------------------------------------------------------|--------|
| I | Funktionale Eignung (Functional Suitability)      | Issue/User-Story + Akzeptanzkriterien vorhanden?                    | ✅ pass — issue #38, 7 user stories with acceptance scenarios, SC-001…SC-008 measurable |
| II | Leistungseffizienz (Performance Efficiency)      | Ressourcen-Impact auf ARM/Raspberry Pi bewertet?                    | ✅ pass — sync service inside existing deployment (no new container); pagination/bulk per constitution II; design ceiling 50k measurements dimensioned |
| III | Kompatibilität (Compatibility)                 | API-Rückwärtskompatibilität und OpenAPI-Docs sichergestellt?         | ✅ pass — URL versioning with preserved legacy routes (FR-041/FR-042); OpenAPI per version + index via springdoc (FR-044); protocol versioning independent (FR-032) |
| IV | Benutzbarkeit (Usability)                        | i18n (DE/EN) + Validierung + WCAG 2.1 AA berücksichtigt?            | ✅ pass — all 5 project languages (de/en/es/fr/it) for new UI text; WCAG 2.1 AA; client+server validation; core workflows ≤ 3 steps |
| V | Zuverlässigkeit (Reliability)                    | Tests grün, Fehlerbehandlung + Transaktionssicherheit geplant?      | ✅ pass — transactional local writes + durable outbox; idempotent sync; interruption test suite (SC-004); Prometheus metrics/alerts (FR-057) |
| VI | Sicherheit (Security)                           | Auth/Authz, keine Secrets im Code, OWASP-Scan geplant?              | ✅ pass — Keychain-only credentials (FR-046); TLS (FR-050); server-side ownership checks on all sync ops (FR-049); no PII in logs (FR-051); OWASP Dependency Check for app dependencies |
| VII | Wartbarkeit (Maintainability)                  | Modulare Architektur + Flyway + JUnit-Tests eingeplant?              | ✅ pass — backend changes stay within the 4 Maven modules; Flyway for all backend schema changes; versioned forward migrations for local schema; JUnit + XCTest; ADRs for major decisions (A6/A10) |
| VIII | Übertragbarkeit (Portability)                 | ARM + AMD64 kompatibel, Docker/Ansible-Deployment geprüft?          | ✅ pass — no new backend target platform (sync service inside existing ARM/AMD64 Docker Compose); iOS app distributed via App Store |

**Post-Phase-1 re-evaluation (2026-11-07)**: all gates remain ✅ — the Phase 1 design (data model, contracts) introduces no new platform, no unversioned public API, no non-transactional write path, and keeps all backend schema changes behind Flyway. No concerns raised.

**Violations requiring justification** (see Complexity Tracking section): none.

## Project Structure

### Documentation (this feature)

```text
specs/008-native-ios-client/
├── plan.md              # This file (/speckit.plan command output)
├── research.md          # Phase 0 output (/speckit.plan command)
├── data-model.md        # Phase 1 output (/speckit.plan command)
├── quickstart.md        # Phase 1 output (/speckit.plan command)
├── contracts/           # Phase 1 output (/speckit.plan command)
│   ├── sync-api.md      # Versioned sync REST endpoints (contract)
│   ├── sync-protocol.md # Wire protocol: messages, cursors, revisions, tombstones
│   └── export-format.md # AI-JSON export/import contract (spec 001 reuse)
└── tasks.md             # Phase 2 output (/speckit.tasks command - NOT created by /speckit.plan)
```

### Source Code (repository root)

```text
sabi/
├── sabi-ios/                              # NEW — native iOS app (Xcode project, not a Maven module)
│   ├── SabiApp/                           # SwiftUI app target
│   │   ├── App/                           # entry point, dependency wiring, sync engine bootstrap
│   │   ├── Features/                      # feature modules: tanks, livestock (fish/coral/invertebrate),
│   │   │                                  # measurements, events, dosing/maintenance, plagues,
│   │   │                                  # sync status, account/sign-in, merge review, consent, export
│   │   ├── Sync/                          # sync engine: state machine, outbox consumer, cursors,
│   │   │                                  # conflict detection/resolution, idempotency
│   │   ├── Persistence/                   # GRDB schema + versioned migrations, DAOs per entity
│   │   ├── Networking/                    # client for /api/v1/sync/* + auth endpoints, token lifecycle
│   │   ├── Export/                        # AI-JSON export/import (spec 001 format)
│   │   └── Resources/                     # Localizable.strings (de/en/es/fr/it)
│   ├── SabiAppTests/                      # XCTest unit tests (sync engine ≥ 90 % coverage)
│   ├── SabiAppUITests/                    # UI tests incl. offline (airplane mode) scenarios
│   └── README.md                          # setup, signing, test instructions
├── sabi-boundary/                         # NEW sync DTOs under de.bluewhale.sabi.model.sync (versioned wire types)
├── sabi-server/                           # NEW sync component: rest/controller/sync + services.sync
│                                          # (sync session, change log, push/ack processing, conflict detection)
├── sabi-database/                         # NEW Flyway migrations: M0 UUID migration (new version dir, e.g.
│                                          # version1_9_0) + sync metadata tables (change log, tombstones,
│                                          # idempotency, device link)
└── sabi-webclient/                        # UNCHANGED — consumes legacy unversioned routes (dual-ID alias layer)
```

**Structure Decision**: Hybrid of the template's Option 3 (mobile + API), adapted to this repository:
- The existing Maven multi-module layout (`sabi-boundary | sabi-server | sabi-webclient | sabi-database`, constitution VII) is **not** restructured. All backend changes for this feature live inside those modules: sync wire DTOs in `sabi-boundary` (shared, versioned), the sync service in `sabi-server`, all backend schema changes as Flyway migrations in `sabi-database`.
- The iOS app is a **new top-level directory `sabi-ios/`** with its own Xcode project and toolchain (Swift Package dependencies). It is deliberately *not* a Maven module — it has no Java code. This isolates platform-specific dependencies (constitution VIII) and keeps the Maven reactor build untouched, so `sabi-server`/`sabi-webclient` builds remain exactly as they are.
- The `sabi-boundary` version-bump + local-install rule (AGENTS.md) applies whenever sync DTOs change, because `sabi-server` consumes it as an external artifact.

## Complexity Tracking

> **Fill ONLY if Constitution Check has violations that must be justified**

No violations — section intentionally empty. (The `sabi-ios/` top-level directory is additive and does not modify the mandated Maven module structure; see Structure Decision.)
