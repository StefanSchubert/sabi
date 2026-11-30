# Sabi — Native iOS Client

Offline-first native iOS client for the Sabi aquarium management platform
(spec `specs/008-native-ios-client`). The app is fully usable without a
backend (FR-014); syncing is trigger-based and never blocks the UI.

## Requirements

| Tool | Version |
|---|---|
| macOS | 15+ (Xcode 27 verified) |
| Xcode | 16+ (Swift 6, `SWIFT_STRICT_CONCURRENCY: complete`) |
| iOS deployment target | 18.0 |

## Project layout

```
sabi-ios/
├── SabiApp.xcodeproj        # generated from project.yml (XcodeGen)
├── project.yml              # single source of truth for targets/settings
├── SabiApp/                 # the app (SwiftUI + GRDB)
│   ├── App/                 # entry point, AppConfig, AppEnvironment
│   ├── Features/            # one folder per feature (Tanks, Account, …)
│   ├── Persistence/         # GRDB AppDatabase, migrations (forward-only), outbox
│   ├── Repositories/        # domain repositories over the local store
│   ├── Sync/                # sync engine, conflict handling, protocol adapters
│   └── Resources/           # Localizable.strings — de/en/es/fr/it (5 languages)
├── SabiAppTests/            # unit tests (no device needed)
└── SabiAppUITests/          # UI + E2E tests (simulator, some opt-in vs. live backend)
```

New Swift files inside `SabiApp/`, `SabiAppTests/` or `SabiAppUITests/` are
picked up automatically (Xcode 16 synchronized file groups) — no pbxproj
edits needed.

## Dependencies

One SPM dependency, pinned in
`SabiApp.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved`:

- **GRDB.swift 7.12.0** (`https://github.com/groue/GRDB.swift`) — local
  SQLite store, WAL journaling.

OWASP Dependency-Check (constitution VI): zero known CVEs for GRDB.swift
7.12.0 as of 2026-11-28 (NVD + full scan, see spec T092). Re-run after any
dependency bump:

```bash
dependency-check \
  -s ~/Library/Developer/Xcode/DerivedData/SabiApp-*/SourcePackages/checkouts \
  -o /tmp/dvcheck -f ALL --nvdApiKey "$NVD_API_KEY"
```

## Running the app

1. Open `SabiApp.xcodeproj` in Xcode.
2. Select the **SabiApp** scheme and an iOS Simulator (iPhone 17 verified).
3. Run (⌘R).

### Signing

`CODE_SIGN_STYLE: Automatic` with bundle ID `de.bluewhale.sabi.app`.
Simulator runs need no team. For a physical device, select your team under
*Signing & Capabilities* (or set `DEVELOPMENT_TEAM` in the build settings).

### DEBUG launch arguments

Configured in Xcode under *Edit Scheme → Run → Arguments* (or passed by the
UI test suites):

| Argument | Effect |
|---|---|
| `-sabi.backendBaseURL http://localhost:8080/sabi` | point the app at the local Docker stack (DEBUG only) |
| `-sabi.syncProtocolVersions 0.9` | advertise a different protocol version (version-mismatch testing, T089) |
| `-ResetLocalStore` | wipe the local SQLite store + Keychain session on launch (fresh start) |
| `-AppleLocale en_US -AppleLanguages (en)` | pin the UI language regardless of device locale |

The production backend is `https://sabi-project.net/sabi` (TLS-only by
construction, FR-050) and is used when no override is present.

## Running the tests

All commands from this directory (`sabi-ios/`):

```bash
# Unit tests (fast, no simulator interaction)
xcodebuild test -project SabiApp.xcodeproj -scheme SabiApp \
  -destination 'platform=iOS Simulator,name=iPhone 17' \
  -only-testing:SabiAppTests

# All UI tests
xcodebuild test -project SabiApp.xcodeproj -scheme SabiApp \
  -destination 'platform=iOS Simulator,name=iPhone 17' \
  -only-testing:SabiAppUITests

# A single E2E suite (e.g. the multi-client concurrency story, T088)
xcodebuild test -project SabiApp.xcodeproj -scheme SabiApp \
  -destination 'platform=iOS Simulator,name=iPhone 17' \
  -only-testing:SabiAppUITests/MultiClientConcurrencyTests
```

### E2E prerequisites (opt-in suites)

The live-backend suites (`MultiClientConcurrencyTests`,
`ProtocolVersionMismatchTests`, `InterruptionSuite`) **skip cleanly** when the
local stack is not reachable. To run them:

1. Start the Docker stack (`devops/sabi_docker_sdk`) — backend on
   `http://localhost:8080/sabi`, MariaDB container.
2. Test account `sabi@bluewhale.de` / `clibanarius` (user_id=1, ADMIN) must
   exist.
3. Run the suites **sequentially** — they share one simulator and a shared
   app-data container; `-ResetLocalStore` in one suite wipes the previous
   suite's local store (and its `e2e-debug.log`).

App-side debug log (UTC):
`Library/Application Support/Sabi/e2e-debug.log` inside the app data container:

```bash
xcrun simctl get_app_container <SIM_UDID> de.bluewhale.sabi.app data
```

## Backend contract changes — boundary version bump (MANDATORY)

The iOS client consumes the same HTTP contract as the webclient. When a
backend API change touches `sabi-boundary` (DTOs, sync protocol, message
codes), the standard repo rule applies — see `AGENTS.md`:

1. **Bump** the artifact version in `sabi-boundary/pom.xml`
   (never reuse an installed version number).
2. **Update** `sabi.boundary.version` in **both** consumer poms:
   `sabi-server/pom.xml` and `sabi-webclient/pom.xml`.
3. **Install**: `cd sabi-boundary && mvn install -DskipTests`.
4. **Verify** the installed jar actually contains the new classes:
   `unzip -l ~/.m2/repository/de/bluewhale/sabi-boundary/<version>/sabi-boundary-<version>.jar | grep <NewClassName>`.

On the iOS side, keep `SabiApp/Sync/` DTOs and the protocol version list
(`AppConfig.syncProtocolVersions`) in sync with the OpenAPI documents
(`/v3/api-docs/v1/sync`), and re-run the E2E suites above.

## i18n (release blocker)

All user-facing strings go through `String(localized:)` with keys in
`SabiApp/Resources/{de,en,es,fr,it}.lproj/Localizable.strings`. Every new key
must exist in **all five** languages (raw UTF-8, no Latin-1, no U+FFFD) —
missing translations block the release (AGENTS.md).
