# Test Architecture (Sabi)

This document is the single source of truth for **how Sabi's Java tests are
categorized, configured and executed**. It covers the `sabi-server` module (which
contains ~400 tests) and the `captcha` module. Read it before adding, moving or
re-tagging a test class — and keep it in sync with the changes.

> Companion documents: `DEVELOPERS_MANUAL.md` (javaagents, EclipseLink/MariaDB
> pitfalls, IDE setup) and `AGENTS.md` (rules for AI agents).

---

## 1. Modules with tests

| Module | Test scope | Runner |
|---|---|---|
| `sabi-server` | 62 test classes, ~409 tests, 4 suite entry points | `mvn test` (Surefire, 6 parallel JVM forks) |
| `captcha` | 2 test classes (pure unit + one web-API test on an ephemeral port) | `mvn test` (Surefire, 1 JVM) |
| `sabi-boundary`, `sabi-webclient`, `sabi-database` | no unit tests (boundary is exercised via server/webclient tests) | — |
| `e2e/` | Playwright browser E2E against the Docker stack — separate toolchain, see `e2e/` | `npx playwright test` |

There is **no root aggregator POM**; each module builds independently. CI runs
as four workflows (see `.github/workflows/README.md`):

| Workflow | Trigger | What runs for `sabi-server` |
|---|---|---|
| `ci-fast.yml` | push / PR on `develop` | `mvn test -Dtest=DeveloperTestSuite,ServiceTestSuite` (both fast suites in one call) + captcha `mvn test` |
| `ci-nightly.yml` | daily schedule on `develop` + manual dispatch | `mvn test -Dtest=ModuleTestSuite` and `mvn test -Dtest=IntegrationTestSuite` (separate calls, **parallel jobs**, each with `-Dsurefire.timeout=2700` fork hang-guard) + captcha `mvn test`; checks out `develop` explicitly |
| `ci-main.yml` | push / PR on `main` | `mvn test` — the **full suite** (all four categories, every class once, with `-Dsurefire.timeout=2700` fork hang-guard) + captcha `mvn test` |
| `security-dependency-check.yml` | weekly schedule + manual dispatch (branch choice) | OWASP dependency checks only, no tests |

All sabi-server invocations in CI additionally pass
`-Dsabi.surefire.forkCount=2` (see §5) and compile the modules per module as in
the old single workflow.

---

## 2. Categories (what a test is *for*, not which layer it lives in)

| Category | Suite class (entry point) | JUnit tag | Purpose & scope | Technical prerequisites |
|---|---|---|---|---|
| **Developer / Fast Feedback** | `DeveloperTestSuite` | `DeveloperTest` | Isolated unit tests: business logic, mappers, validators, security helpers, architecture rules. No external systems, no Spring context, no mocks of infrastructure — only plain Mockito where a collaborator is needed. Runs in seconds; the loop for local development. | **None** — no Docker, no DB, no network. |
| **Module / API** | `ModuleTestSuite` | `ModuleTest` | Outward-facing REST contracts: request/response handling, serialization, Bean Validation errors, security filters + JWT, HTTP status codes. The service/persistence layer behind the controller is **mocked** (`@MockitoBean`). | Spring Boot web context (random port) + one MariaDB Testcontainer **per JVM** — the container exists only to satisfy JPA auto-configuration, it is never queried (see `CommonTestController`). Deliberate deviation, see §6. |
| **Service / Component** | `ServiceTestSuite` | `ServiceTest` | The service under test is **real and not mocked**; its dependencies (repositories, mappers, other services) are mocked with Mockito. No Spring context is started, because the component itself is fully constructible (`@InjectMocks`). Used when a service has no infrastructure-relevant behaviour worth testing in a real context. | **None** — plain Mockito unit tests. |
| **Integration** | `IntegrationTestSuite` | `IntegrationTest` | Cooperation of several **real** components with real technical dependencies: Spring context, EclipseLink/JPA, transactions, Flyway migrations, scheduler runs, email flows. Infrastructure is **provisioned by the tests themselves** (MariaDB Testcontainer per test class) — nothing is required to be installed on the dev machine. | **Docker** (Testcontainers). A Docker runtime with enough RAM for `forkCount` containers. |

Categories are assigned by **actual test purpose and technical prerequisites**,
not by the Java package or class name. The JUnit **tag on each test class is the
only coupling** between a class and its suite — packages are scanned at the
`de.bluewhale.sabi` root, so a new sub-package is picked up automatically.

### What "mocked" means in each category (deliberate choices)

- **Module/API**: all repositories *and* most services are `@MockitoBean` mocks;
  the real beans under test are the controller, the security chain and JSON
  (de)serialization. `TokenAuthenticationService` is real (a valid JWT must be
  minted for authenticated calls).
- **Service/Component**: repositories/mappers are Mockito mocks; the service's
  own logic (ownership checks, normalization, soft-delete semantics) is what is
  asserted.
- **Integration**: nothing persistence-related is mocked — real MariaDB via
  `@ServiceConnection`, real EclipseLink, real Flyway (the migration scripts from
  the `sabi-database` module are a test resource of `sabi-server`, so every
  integration run also validates the current schema state). Only *external*
  collaborators are mocked: `JavaMailSender` (SMTP), `Clock`, HTTP endpoints.

---

## 3. How to run the tests

All commands run from `sabi-server/` unless stated otherwise.

| Goal | Command | What runs |
|---|---|---|
| **Full suite (what CI does)** | `mvn test` | All 62 test classes, once each. |
| Developer category only (fast loop) | `mvn test -Dtest=DeveloperTestSuite` | 6 classes, 39 tests, **no Docker needed**, seconds. |
| Module/API category only | `mvn test -Dtest=ModuleTestSuite` | 15 classes (Spring context + MariaDB container per fork). |
| Service/Component category only | `mvn test -Dtest=ServiceTestSuite` | 4 classes, no Docker needed. |
| Integration category only | `mvn test -Dtest=IntegrationTestSuite` | 37 classes, Docker required. |
| One class only (IDE or CLI) | `mvn test -Dtest=TankServiceTest` | that class, with all its infrastructure. |
| captcha module | `cd captcha && mvn test` | 2 classes (web app boots in-process on an ephemeral port). |

**No double execution can happen:** the four `*Suite.java` classes do not match
Surefire's default include patterns (`*Test`, `*Tests`, `Test*`, `*TestCase`),
so a plain `mvn test` never triggers the suite mechanism implicitly, and a
suite invocation never re-runs classes that were also matched directly. The tags
(`DeveloperTest`, `ModuleTest`, `ServiceTest`, `IntegrationTest`) are mutually
exclusive per class, so a class belongs to exactly one suite.

**Rule: name every new test class `...Test`** (surefire default include) and give
it exactly one category tag. The `...IT` suffix is **banned** — there is no
Failsafe plugin, so an `...IT` class would silently never run under Maven.

---

## 4. Full assignment of all test classes (sabi-server, Dec 2026)

### Developer / Fast Feedback — `@Tag("DeveloperTest")` (6 classes, no Docker)

| Class | What it covers |
|---|---|
| `ArchitectureTest` | ArchUnit rules on the production code (layering, naming). |
| `model.sync.SyncDtoWireFormatTest` | JSON wire format of the sync DTOs (serialization stability). |
| `rest.controller.support.DualIdAliasResolverTest` | Pure resolver helper logic. |
| `security.PasswordPolicyTest` | passay-based password policy decisions. |
| `security.TokenAuthenticationServiceTest` | JWT sign/verify contract (HMAC, claims, expiry) — service instantiated directly. |
| `services.ReminderTrendChartRendererTest` | Pure PNG rendering (AWT/ImageIO), no context. |

### Module / API — `@Tag("ModuleTest")` (15 classes, Spring context + container)

| Class | Notes |
|---|---|
| `rest.controller.AquariumEventControllerTest` | renamed from `...IT` 2026-12-26 (was mock-based, see §7) |
| `rest.controller.AquariumIoTControllerTest` | |
| `rest.controller.DosingControllerTest` | renamed from `...IT` 2026-12-26 |
| `rest.controller.FishCatalogueAdminControllerTest` | |
| `rest.controller.FishCatalogueControllerTest` | |
| `rest.controller.FishStockControllerTest` | |
| `rest.controller.MaintenanceControllerTest` | renamed from `...IT` 2026-12-26; largest module test (validation/403/409 matrix) |
| `rest.controller.MeasurementControllerTest` | |
| `rest.controller.MotdControllerTest` | smallest example of the pattern (mocked service) |
| `rest.controller.PlagueCenterControllerTest` | |
| `rest.controller.StatsControllerTest` | |
| `rest.controller.TankControllerTest` | |
| `rest.controller.UnitControllerTest` | |
| `rest.controller.UserAuthControllerTest` | also spins up a dumbster SMTP server for the registration mail |
| `rest.controller.UserProfileControllerTest` | |

All extend `CommonTestController` (shared `RestClient` on a random port, real
`TokenAuthenticationService`, shared static MariaDB container — see §6).

### Service / Component — `@Tag("ServiceTest")` (4 classes, plain Mockito)

| Class | Notes |
|---|---|
| `services.AquariumEventServiceTest` | `@ExtendWith(MockitoExtension)`, repositories mocked. |
| `services.DosingServiceTest` | ownership + normalization logic, mapper mocked. |
| `services.MaintenanceServiceTest` | 18 tests covering the maintenance domain service. |
| `services.PublicReportServiceTest` | report aggregation logic, mocked deps. |

### Integration — `@Tag("IntegrationTest")` (37 classes, Docker required)

*Persistence (9)* — real MariaDB + EclipseLink; always create test users via
`UserRepository` in `@BeforeEach`, call `em.clear()` after `saveAndFlush()`
(EclipseLink L1 cache — see `DEVELOPERS_MANUAL.md`):

`FishCatalogueRepositoryTest`, `MeasurementRepositoryTest`,
`OidcProviderLinkRepositoryTest`, `OptimisticLockingTest`,
`ReminderDeliveryRecordRepositoryTest`, `TankFishStockRepositoryTest`,
`TankRepositoryTest`, `TestContainerSampleTest` (reference example for the
container/Flyway setup), `UserRepositoryTest`.

*Scheduler (2)*: `ReminderSchedulerExtensibilityTest`, `ReminderSchedulerTest`
(real scheduler run against real data, `JavaMailSender` + `Clock` mocked).

*Services with real DB (15)* — service under test is real, repositories are
real, only external collaborators mocked: `CoralServiceTest`,
`EmailReminderServiceImplTest`, `FishCataloguePerformanceTest` (additionally
`@Tag("performance")` — it is a regression benchmark, keep both tags),
`FishCatalogueServiceTest`, `FishStockServiceTest`,
`InvertebrateCatalogueServiceTest`, `InvertebrateStockServiceTest`,
`MeasurementServiceTest`, `NotificationServiceReminderEmailTest`,
`NotificationServiceTest`, `PlagueCenterServiceTest`, `ReefDataExportServiceTest`,
`RemoveTankStockSoftDeleteIntegrationTest`, `TankServiceTest`, `UserServiceTest`.

*Sync (11, `services.sync`)* — the offline-first sync protocol: real
repositories + real chglog table: `ChangeLogBackfillServiceTest`,
`ChangeLogWriterTest`, `ChangePullServiceTest`, `DomainChangeObserverTest`,
`MergeServiceTest`, `PushServiceTest`, `ReferenceServiceTest`, `SyncAckServiceTest`,
`SyncDomainApplierTest`, `SyncSessionServiceTest`, `SyncStatusServiceTest`.

---

## 5. Parallel execution, containers and Spring contexts

Configured in `sabi-server/pom.xml` (Surefire 3.7.0):

- **`forkCount`, `reuseForks=true`** — Surefire starts the configured number of
  JVMs and distributes the test classes across them. Each fork that needs it
  starts **its own MariaDB Testcontainer** and its **own Spring context**, so the
  per-class container and context churn overlaps across forks. With the default
  of 6 forks the full suite runs in ≈ 2–4 min instead of 10+ minutes serially.
  The fork count is a pom property (`sabi.surefire.forkCount`, default **6** for
  local development — the 12 GB Colima VM setting, measured green). **CI passes
  `-Dsabi.surefire.forkCount=2` explicitly**, because GitHub-hosted runners have
  just 2 vCPU / 7 GB RAM; six forks × (heap capped 2 GB + MariaDB container)
  would OOM/oversaturate them. The JVM heap caps below are identical everywhere —
  only the fork count differs, and only where CI says so. The nightly and main
  workflows additionally pass **`-Dsurefire.timeout=2700`** (Surefire
  `forkedProcessTimeoutInSeconds`, verified with Surefire 3.7.0): a forked test
  JVM that is not done after 45 min is terminated with an explicit
  "There was a timeout in the fork" build error. Background: nightly run #1
  (2026-12-27) sat in `ModuleTestSuite` for 58+ min on the GitHub runner without
  completing (local baseline with the same `forkCount=2`: 3 min 07 s) — the
  guard turns that class of hang into an early, diagnosable failure.
- **JVM memory is capped**: `-Xmx2g -XX:MaxMetaspaceSize=1g` in `argLine`.
  Without the cap each fork would default to ~¼ of host RAM (8 GB) and several
  forks together would exhaust the machine.
- **Docker runtime RAM**: with 6 forks each reserving ~2 GB heap plus a MariaDB
  container, keep the Docker VM (Colima / Docker Desktop) at **≥ 8 GB RAM**.
  If you must reduce parallelism, lower `forkCount` — do **not** touch the
  heap caps or the container setup without re-measuring.
- **`TESTCONTAINERS_DOCKER_SOCKET_OVERRIDE=/var/run/docker.sock`**: set for
  VM-based Docker runtimes (Colima). The socket path visible on the macOS host
  is dead inside the VM; Testcontainers mounts it into Ryuk, which then cannot
  reach the daemon and dies ("Wait strategy failed"). On Docker Desktop this
  override is the correct path anyway, so the variable stays.
- **`argLine` javaagents** (see `DEVELOPERS_MANUAL.md` for details and IDE setup):
  `spring-instrument` (EclipseLink weaving) and `mockito-core` (pre-attached
  inline-mock-maker, because runtime self-attach will be disabled by future JDKs).
- **Container lifecycle**: each integration test class owns a `static`
  `MariaDBContainer` (`@Container @ServiceConnection`, image pinned in
  `util.TestContainerVersions` → MariaDB 12.2.2) that the JUnit Testcontainers
  extension (or Spring Boot's `ServiceConnectionExtension`, for classes without
  the class-level `@Testcontainers` annotation) starts before and stops after
  the class. Spring Boot injects the JDBC URL into the context, so **one new
  container per test class per fork** — Flyway migrates it on context startup.
- **Context lifecycle**: most Spring-context classes carry
  `@DirtiesContext(classMode = AFTER_CLASS)` because the datasource is bound to
  a container that dies after the class; the context must not be cached against a
  dead URL. Contexts with different datasource URLs are never shared, so there is
  no cross-class state leakage.
- **Testcontainers image pinning**: always use `TestContainerVersions.MARIADB_12_2_2`
  (or add a new constant there) — never a bare image string.

---

## 6. Deliberate deviations & known limitations

1. **Module/API tests run a real Spring web context + MariaDB container even
   though everything below the controller is mocked.** The container exists only
   to satisfy JPA auto-configuration (`JPAConfig` needs a live datasource); it is
   never queried. This is documented in `CommonTestController`. The alternative
   (`@WebMvcTest`-style slices) would drop the real security chain, the real JWT
   filter and the real JSON negotiation from the test — which is exactly what this
   category exists to verify. Cost: one container per fork, paid for by the 6-fork
   parallelism. **Before refactoring `CommonTestController`, weigh this trade-off.**
2. **`FishCataloguePerformanceTest`** carries two tags (`performance`,
   `IntegrationTest`). It runs in the normal full suite (CI) and in the
   Integration suite; the `performance` tag marks its purpose. If it becomes
   flaky on CI, exclude it explicitly — do **not** remove it from the full suite
   silently.
3. **captcha module has no suites.** With two test classes the suite mechanism
   would be pure ceremony: `CheckerTest` (Module/API in spirit — boots the real
   app in-process and calls its REST API) and `QAGeneratorTest` (Developer in
   spirit — pure unit test). Plain `mvn test` covers both. If the module grows,
   introduce tags and a suite there as well. `CheckerTest` uses `RANDOM_PORT` +
   `@LocalServerPort` since 2026-12-26 — before, it pinned `DEFINED_PORT`
   (`server.port=8081` from the app's `application.yml`) and failed whenever the
   local devops compose stack (which publishes 8081) was running.
4. **No Failsafe plugin.** `*IT` suffixes are banned in this repository (see §3).
   Everything that must run under Maven is a `*Test` class; category membership
   comes from the tag, not from the name.

---

## 7. Placing a new test class (checklist)

1. **Decide the purpose first, not the layer:**
   - Only logic of one class/collaborator set, everything else mocked →
     **Developer** if it is a helper/mapper/validator/security concern, or
     **Service/Component** if the subject is a service implementation.
   - HTTP contract of a REST endpoint (status codes, payloads, auth behaviour) →
     **Module/API**: extend `CommonTestController`, `@MockitoBean` the repositories,
     mint a real JWT via `tokenAuthService`.
   - Real database / JPA / transactional behaviour, scheduler runs, migrations →
     **Integration**: copy the container block from `TestContainerSampleTest`
     (`static MariaDBContainer` + `@ServiceConnection`), use real repositories,
     mock only externals (SMTP, clocks).
2. **Name it `...Test`** in the matching package (`services`, `persistence`,
   `rest.controller`, ...). Never `...IT`.
3. **Add exactly one category tag** at class level: `@Tag("DeveloperTest" |
   "ModuleTest" | "ServiceTest" | "IntegrationTest")` — this is what puts it into
   a suite. If the test also serves another purpose (e.g. benchmarking), add the
   secondary tag *in addition* (see `FishCataloguePerformanceTest`).
4. **Run the affected suite**, then the full suite: `mvn test`.
5. **Update this file** (class table in §4 and counts in §1) — the tables are
   checked against `git` history, a stale table is a bug.

---

## 8. Change log of this architecture

- **2026-12-27**: `UserAuthControllerTest` no longer uses dumbster's static
  `SimpleSmtpServer.start(int)` (dumbster 1.6, dated 2005 — lost-wakeup race:
  the accept thread's `notifyAll()` can land before the caller's `wait()`, then
  the fork hangs forever; identified via CI thread dumps after nightly run #1
  and the ci-main full-suite fork-timeout). The test now starts dumbster's
  accept loop itself and probes TCP port 2525 with a 10 s timeout, so a bind
  failure fails the test cleanly instead of hanging the fork.
- **2026-12-27**: CI nightly split into three parallel jobs (captcha / Module /
  Integration) after run #1 showed the old single job's `ModuleTestSuite` step
  hanging for 58+ min on the GitHub runner (local baseline, same `forkCount=2`:
  3 min 07 s). Both suite invocations now carry `-Dsurefire.timeout=2700` as a
  fork hang-guard, and failing jobs upload surefire reports + Docker state as
  artifacts. `ci-main.yml` (full suite) received the same guard + artifact and
  the MariaDB image pre-pull. No test class was moved or re-tagged.
- **2026-12-26**: consolidation (this document).
  - `IntegrationTestSuite` now scans the whole `de.bluewhale.sabi` root; before,
    it missed `de.bluewhale.sabi.services`(+`.sync`) and 12 IntegrationTest-tagged
    classes ran in **no** suite.
  - `AquariumEventControllerIT`, `DosingControllerIT`, `MaintenanceControllerIT`
    were renamed to `...Test`. They were fully mock-based Module/API tests, but
    the `*IT` suffix excluded them from Surefire's default run — **they never ran
    in CI** (verified: 0 occurrences in the baseline `mvn test` report).
  - 13 service tests that boot a full Spring context + MariaDB container were
    re-tagged `ServiceTest` → `IntegrationTest` (their technical prerequisites
    are integration-level); the 4 pure-Mockito service tests stay `ServiceTest`
    and define the Service/Component category.
  - `TokenAuthenticationServiceTest`, `ReminderTrendChartRendererTest` (previously
    untagged) and `FishCataloguePerformanceTest` (previously `performance` only,
    in no suite) are now covered by suites.
  - Removed two zero-byte empty "test" files (`OidcUserServiceTest.java`,
    `OidcAuthControllerTest.java`) that contained no code.
  - Suite classes got explicit javadoc; `@SelectPackages` simplified to the root
    package everywhere (tags keep categories mutually exclusive).
  - `captcha/CheckerTest` switched from `DEFINED_PORT` (hardcoded 8081, colliding
    with the local compose stack) to `RANDOM_PORT` + `@LocalServerPort`; all
    assertions unchanged.
