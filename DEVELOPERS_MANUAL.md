# Developers Manual

The following helps new developers to set up the required local build environment.

## Contents

- [Technology Stack](#technology-stack)
  - [Common](#common)
  - [Client site](#client-site)
  - [Server side](#server-side)
- [Architectural Notes](#architectural-notes)
  - [Current Code-Quality State](#current-code-quality-state)
- [Setting up the development environment](#setting-up-the-development-environment)
  - [Preconditions](#preconditions)
  - [Prepare your local docker environment](#prepare-your-local-docker-environment)
  - [Dev-Environment for a frontend engineer working on sabi-webclient module](#dev-environment-for-a-frontend-engineer-working-on-sabi-webclient-module)
    - [JSF/Facelets — No Hot-Reload](#jsffacelets-no-hot-reload)
    - [IntelliJ: JSF/Facelets Namespace Resolution (false positives)](#intellij-jsffacelets-namespace-resolution-false-positives)
    - [Spring Security + JSF: Forward vs. Redirect](#spring-security-jsf-forward-vs-redirect)
  - [Dev-Environment for engineers working on the sabi-ios native client](#dev-environment-for-engineers-working-on-the-sabi-ios-native-client)
    - [Starting the app locally — options](#starting-the-app-locally-options)
    - [Configuration management — how the client is pointed at a backend](#configuration-management-how-the-client-is-pointed-at-a-backend)
  - [Dev-Environment for a backend engineer to work on sabi-server](#dev-environment-for-a-backend-engineer-to-work-on-sabi-server)
    - [Preparations](#preparations)
    - [Database-Evolution](#database-evolution)
      - [TIMESTAMP Columns — no implicit defaults (incident 2026-12-22, see INCIDENT.md)](#timestamp-columns-no-implicit-defaults)
      - [Add the following profile to your maven settings.xml](#add-the-following-profile-to-your-maven-settingsxml)
      - [Used maven goals on module sabi-database](#used-maven-goals-on-module-sabi-database)
    - [Working on sabi-server](#working-on-sabi-server)
      - [JUnit testing](#junit-testing)
        - [EclipseLink javaagent](#eclipselink-javaagent)
        - [Mockito javaagent (test JVM only)](#mockito-javaagent-test-jvm-only)
        - [Test Users and FK Constraints in Repository Tests](#test-users-and-fk-constraints-in-repository-tests)
        - [EclipseLink L1 Cache in Repository Tests](#eclipselink-l1-cache-in-repository-tests)
      - [Preparing your production and IDE environment](#preparing-your-production-and-ide-environment)

## Technology Stack

### Common

* Java 25
* openAPI3 (Swagger) via springdoc-v2
* ARM-Platform (raspberryPis)
* IPv6 DynDNS (at least for the start)

### Client site
As you desire, the server API will be open, so that everyone might develop their own client or interface their existing product against sabi. 
However, to start with this project involves a

* JSF2.3 based WebClient
* Primefaces 16.x
* Spring-Boot-4

Why JSF and not some current modern framework like angular or VUE? In fact, it took me quite a while to came to a decision here.
The two main reasons for me are:

(Please read also: https://github.com/StefanSchubert/sabi/wiki/09.-Design-Decisions#92-frontend-technology - as I changed my mind a bit on this in between)

* I don't believe that the traffic will be that big, that the server (though a raspberryPi at the beginning) can't handle it, so that I need to shift the resources (session, logic) rather to the client side.
* Though since 2014-2017 it became rather quiet around the mature JSF technology (at least according the web barometers), I see today more JSF based applications in business life, that needs maintenance than writing new angular ones. So I decided to improve my skills in JSF again.

### Server side
* Spring-Boot 4 Application
* REST
* JPA 2.x (Eclipselink instead of Hibernate)
* jUnit
* MariaDB 10.x

----

## Architectural Notes

Before starting to contribute on this project, make sure that you have read the architectural notes in the [wiki](https://github.com/StefanSchubert/sabi/wiki) which
are based upon arc42 templates.

### Current Code-Quality State

[![CodeQL](https://github.com/StefanSchubert/sabi/actions/workflows/codeql-analysis.yml/badge.svg)](https://github.com/StefanSchubert/sabi/actions/workflows/codeql-analysis.yml)
[![CI – Fast Feedback (develop)](https://github.com/StefanSchubert/sabi/actions/workflows/ci-fast.yml/badge.svg)](https://github.com/StefanSchubert/sabi/actions/workflows/ci-fast.yml)
[![CI – Nightly Integration (develop)](https://github.com/StefanSchubert/sabi/actions/workflows/ci-nightly.yml/badge.svg)](https://github.com/StefanSchubert/sabi/actions/workflows/ci-nightly.yml)
[![CI – Full Tests (main)](https://github.com/StefanSchubert/sabi/actions/workflows/ci-main.yml/badge.svg)](https://github.com/StefanSchubert/sabi/actions/workflows/ci-main.yml)
[![Security – OWASP Dependency Check](https://github.com/StefanSchubert/sabi/actions/workflows/security-dependency-check.yml/badge.svg)](https://github.com/StefanSchubert/sabi/actions/workflows/security-dependency-check.yml)

----

## Setting up the development environment

With a look at [Building-Block View](https://github.com/StefanSchubert/sabi/wiki/05.-Building-Block-View) from the arc42 documentation you see that sabi is not just a single app but consists of using several modules that are configured to work together. Your environment might look different, depending on which module you intent to work on, but the good news is that we already rely on docker here, which makes the setup for you so much easier.

### Preconditions

* You have a JDK25 and current Maven installed
* You have docker installed on your machine, and you know docker usage fairly well.
* As we are using the org.owasp dependency check you will require to register yourself at https://nvd.nist.gov/
  to get an API-KEY, which you can store in the properties section of your local settings.xml like this:

        <properties>
            <nvd.api.key>YOUR_API_KEY</nvd.api.key>
        </properties>

* If you work with IntelliJ: see section "JSF/Facelets Namespace Resolution" below to suppress
  Facelets false-positive warnings in the IDE.

### Prepare your local docker environment

Do some maven builds in the following order:
1. mvn package on captcha-light
2. mvn install on sabi-boundary
3. mvn package on sabi-server

Next you run this script:

  devops/sabi_docker_sdk/copyjars.sh

Which makes sure that the docker container gets the required jar module assets. 

### Dev-Environment for a frontend engineer working on sabi-webclient module

That's fairly easy. Go to devops/sabi_docker_sdk have a look into the docker-compose.yml.
You may need to do some port tweaking in case it collides with your personal environment, but all you need to do is a

`docker-compose up -d`

and there you are. Give it 2 min for the services to come up and then your you can access 

* the swagger-APIs here:
  * Captcha: http://localhost:8081/captcha/swagger-ui.html
  * Sabi-Service: http://localhost:8080/sabi/swagger-ui.html
  
* the Faked SMTP Server to Catch all Registration-Workflow Emails:
  * http://localhost:5080
  
* the database (though you won't need it) via your favorite DB-Browser here:
  * User: sabiapp / Password: sabi123  
  * jdbc:mariadb://localhost:3306/sabi
  
Now you can pick up your favourite IDE (as the module is maven based), and
launch 
`sabi-webclient/src/main/java/de/bluewhale/sabi/webclient/SpringPrimeFacesApplication.java`

After that you can access the current's frontend stage at:

  http://localhost:8088/index.xhtml

You may login with the following test user:

    sabi@bluewhale.de/clibanarius

or register a new one. 

<a id="jsffacelets-no-hot-reload"></a>
#### JSF/Facelets — No Hot-Reload

**XHTML changes always require a full server restart.** There is no hot-reload for Facelets
in JoinFaces/Spring Boot:

- Even with `joinfaces.jsf.project-stage: development`, compiled Facelets views are **cached** at
  startup and never reloaded from the classpath.
- Copying changed XHTML files into `target/classes/` has **no effect** — the embedded Tomcat reads
  from the classpath that was scanned at boot time.
- **Symptom of a stale view**: auto-generated JSF component IDs (e.g. `j_idt30`) instead of
  explicitly assigned IDs (e.g. `tankSelector`), or AJAX partial-updates silently failing because
  the target component ID doesn't exist in the DOM.

**Rule: After every XHTML change → restart the server → only then test.**

#### IntelliJ: JSF/Facelets Namespace Resolution (false positives)

**Background — the DOCTYPE dilemma**

All Facelets source files in `sabi-webclient` use `<!DOCTYPE html>` (HTML5). This is correct for
browsers and enables modern HTML5 attributes (e.g. `loading="lazy"` on `<img>`). However,
IntelliJ's HTML5 validator does not understand XML namespace prefixes (`f:`, `h:`, `p:`, etc.)
because HTML5 has no concept of XML namespaces. As a result, IntelliJ reports false positives such as:

> `f:metadata` cannot be resolved  
> `h:outputText` is not a valid HTML element  
> `p:panel` is not a valid HTML element

These warnings are **IDE-only false positives**. The JSF runtime (JoinFaces/Spring Boot) processes
Facelets as XML internally, so everything works correctly at runtime regardless.

**Note on JSF plugin support:** IntelliJ IDEA Ultimate ships with a "Jakarta EE: JavaServer Faces"
plugin, but its JSF Facelet file type and facet configuration do **not** work with JoinFaces/Spring
Boot projects (no `faces-config.xml`, non-standard deployment). The plugin-based solutions
(File Types → JSF Facelet, or Module Facet → JavaServer Faces) are therefore not applicable here.

**Fix: Suppress "Unknown HTML tag" inspection for `*.xhtml` via custom scope**

1. Open **Settings** (`⌘,`) → **Editor → Inspections**
2. In the search box type `Unknown HTML tag` → select the entry under **HTML**
3. At the bottom of the panel click the scope `+` icon → **Add Scope**
4. In the scope dialog click **+** → **Local** → name it e.g. `xhtml-facelets`
5. In the pattern field enter: `file[sabi-webclient]:*.xhtml`  
   (or `file:*.xhtml` to cover all modules)
6. Click **OK** — the new scope row appears in the list
7. Set its severity column to **No highlighting (suppress)**
8. Repeat steps 2–7 for the inspection **"Unknown XML tag"** if it also fires

After closing Settings the false positives on `f:metadata`, `h:outputText`, `p:panel` etc.
disappear for all `.xhtml` files while HTML validation remains active for regular `.html` files.

<a id="spring-security-jsf-forward-vs-redirect"></a>
#### Spring Security + JSF: Forward vs. Redirect

**Never use `successForwardUrl()` in combination with JSF.**

A servlet forward after successful authentication carries the login form's
`jakarta.faces.ViewState` POST parameter into the target page. JSF then tries to apply the login
page's saved state onto the target page's component tree, which leads to an
`ArrayIndexOutOfBoundsException` in `UIComponentBase.restoreState`.

**Always use `defaultSuccessUrl(url, true)`** — this issues an HTTP 302 redirect so that the
browser makes a fresh GET request and JSF builds a new view without any state conflict.

### Dev-Environment for engineers working on the sabi-ios native client

The native iOS client (`sabi-ios/`, spec `specs/008-native-ios-client`) is an
offline-first SwiftUI app (GRDB local store, trigger-based sync). See
`sabi-ios/README.md` for the test suites and the boundary-version-bump rule.
This section covers **starting it locally against the Docker stack**.

Prerequisites: macOS 15+ with Xcode 16+ (Xcode 27 verified) and an iOS
simulator (deployment target iOS 18).

<a id="starting-the-app-locally-options"></a>
#### Starting the app locally — options

**Option 1.1 — Start the Docker stack (backend)**

Same as for the webclient (see above): `devops/sabi_docker_sdk` →
`docker-compose up -d`. The backend is then reachable at
`http://localhost:8080/sabi`; test account `sabi@bluewhale.de/clibanarius`.

**Option 1.2 — Xcode (primary workflow)**

1. Open `sabi-ios/SabiApp.xcodeproj`, select scheme **SabiApp** and a simulator
   (iPhone 17 verified).
2. *Edit Scheme → Run → Arguments*, add:

       -sabi.backendBaseURL http://localhost:8080/sabi

3. Run (⌘R). Add `-ResetLocalStore` for a fresh start (wipes the local SQLite
   store + Keychain session on launch).

**Option 1.3 — CLI script (no Xcode UI)**

       cd sabi-ios
       ./ios_local_dev.sh                 # normal start (keeps the local store)
       RESET=1 ./ios_local_dev.sh         # fresh start (wipes local store + Keychain)
       SIM_UDID=<uuid> ./ios_local_dev.sh # different simulator

The script builds the DEBUG app and launches it on the simulator with
`-sabi.backendBaseURL http://localhost:8080/sabi`. It defaults to the project's
iPhone 17 simulator (`13C65B5E-8394-4CD6-AFC6-43267BC966A7`); on a different
machine list your simulators with `xcrun simctl list devices available` and
override `SIM_UDID`.

**Option 1.4 — IntelliJ run configuration (manual, ~30 s)**

IntelliJ IDEA stores run configurations in `.idea/workspace.xml` (user
storage; `.idea/` is git-ignored) and does **not** pick up shared run
configurations from a project folder — so create the configuration once:
*Run → Edit Configurations → + → Shell Script*, then fill in:

| Field | Value |
|---|---|
| Name | `iOS: SabiApp local Docker (Simulator)` |
| Script path | `$PROJECT_DIR$/sabi-ios/ios_local_dev.sh` |
| Working directory | `$PROJECT_DIR$/sabi-ios` |
| Interpreter path | `/usr/bin/env` |
| Interpreter options | `zsh` |
| Execute in terminal | checked |

The same overrides as Option 1.3 — `SIM_UDID`, `SABI_BACKEND_URL`, `RESET=1` —
are set as environment variables in the configuration. (Modelled 1:1 on the
existing `server_redeploy mit boundary und flyway` configuration.)

<a id="configuration-management-how-the-client-is-pointed-at-a-backend"></a>
#### Configuration management — how the client is pointed at a backend

Single source of truth: `sabi-ios/SabiApp/App/AppConfig.swift`. The design is
deliberately two-layer:

| Layer | Value | Scope |
|---|---|---|
| Compile-time default | `https://sabi-project.net/sabi` (TLS-only, FR-050) | always — this is the production backend, hardcoded in code |
| Runtime override | `UserDefaults` key `sabi.backendBaseURL`, set via launch argument `-sabi.backendBaseURL <url>` (iOS writes `-key value` argv pairs into `UserDefaults.standard` automatically) | **DEBUG builds only** — the read is wrapped in `#if DEBUG` and compiled out of Release |

Consequences:

- **A Release build cannot be repointed.** It always talks to
  `https://sabi-project.net/sabi`. There is no Info.plist key, build setting or
  server-driven configuration — the "injection" exists exclusively for DEBUG
  builds via launch arguments (Options 1.2–1.4 all use the same mechanism).
- The simulator shares the Mac's network, so `http://localhost:8080/sabi`
  reaches Docker. On a **physical device**, use the Mac's LAN IP instead
  (e.g. `http://192.168.x.y:8080/sabi`) — `localhost` on a device is the device
  itself.
- **Offline testing:** point at a dead port, e.g.
  `-sabi.backendBaseURL http://127.0.0.1:9/sabi` (the E2E interruption suites do
  exactly this).
- A second DEBUG-only override exists: `-sabi.syncProtocolVersions 0.9`
  (comma-separated) to exercise protocol version-mismatch behaviour against the
  live server. The default is `["1.0"]`; without a common version the server
  answers HTTP 426 and the app must stop syncing.

### Dev-Environment for a backend engineer to work on sabi-server

#### Preparations

Do all the steps above which are required as frontend-engineer.

Understand when working on sabi-boundary than you need to do a maven install 
so that maven builds of sabi-server and sabi-webclient can fetch your changes. 

#### Database-Evolution

Schema evolution follows the flyway approach, as all changes will be rolled out to production only through flyway.
Meaning pre-existing scripts in

`sabi-database/src/main/resources/db/migration/version*`

are immutable to you, you require to add a new one for any changes.

<a id="timestamp-columns-no-implicit-defaults"></a>
##### TIMESTAMP Columns — no implicit defaults (incident 2026-12-22, see INCIDENT.md)

Never declare a `TIMESTAMP` column without an explicit `DEFAULT`, and prefer `DATETIME` for
business-date columns. On MariaDB 10.x (production) the server default
`explicit_defaults_for_timestamp=0` silently turns the first `NOT NULL` TIMESTAMP column of a
table into `DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP`. Any raw batch `UPDATE`
(e.g. a Flyway backfill) then rewrites those columns to `NOW()` on every touched row — JPA is
bypassed, the audit columns stay untouched, and the damage only shows up later (this is how
`measurement.measured_on` / `plague_record.observed_on` got overwritten on 2026-12-22).
Note that dev (MariaDB 12.x) defaults to `explicit_defaults_for_timestamp=1` and does **not**
reproduce the trap, so validate against the production schema via `SHOW CREATE TABLE` when in
doubt. Migration `V1_10_0_2` converts the affected legacy columns to DATETIME.

##### Add the following profile to your maven settings.xml

To ease the work with flyway you should add the following snippet to your maven profile or settings.xml:

```
   <profiles>
    <profile>
        <!-- Used for local environment development to setup the sabi database -->
        <id>db_local_secrets_sabi</id>
        <activation>
            <activeByDefault>false</activeByDefault>
        </activation>
        <properties>
                <mariadb.schema>sabi</mariadb.schema>
                <mariadb.server.name>localhost</mariadb.server.name>
                <mariadb.server.port>3306</mariadb.server.port>
                <mariadb.server.app.username>sabiapp</mariadb.server.app.username>
                <mariadb.server.app.password>sabi123</mariadb.server.app.password>
        </properties>
    </profile>
   </profiles>
```

##### Used maven goals on module sabi-database

| Maven command | Purpose  |
| ------------- |-------------| 
| mvn clean install -P configure_flyway db_local_secrets_sabi | Setup/Reinstall the database schema | 
| mvn flyway:migrate -P configure_flyway db_local_secrets_sabi | Apply Schema changes      | 
| mvn flyway:validate -P configure_flyway db_local_secrets_sabi | Validate schema      | 
| mvn flyway:repair -P configure_flyway db_local_secrets_sabi | Repair flyway metadata       | 


#### Working on sabi-server

Nothing very special here, except two things you need to know:

##### JUnit testing

Introducing new functionalities requires the addition of JUnit tests.

**Test categories, class assignment and per-suite execution:** see
[`TEST_ARCHITECTURE.md`](./TEST_ARCHITECTURE.md) in the repository root — it is the
single source of truth for the four categories (Developer / Module-API / Service-Component /
Integration), which class belongs where, and how to run a single category
(`mvn test -Dtest=DeveloperTestSuite` etc.). New test classes: read its §7 checklist first.

**Running the suite:** plain `mvn test` in `sabi-server`. Surefire forks **6 parallel JVMs**
(`forkCount=6` in `pom.xml`) — each fork starts its own MariaDB Testcontainer and Spring
context, so the full suite (62 classes / ≈ 409 tests as of Dec. 2026) finishes in roughly
**two to four minutes** instead of the 10+ minutes a serial run needs. The parallel forks
cost RAM in the Docker VM (each fork reserves ~2 GB heap plus a MariaDB container), so keep
the Docker runtime (Colima / Docker Desktop) at **at least 8 GB RAM** when running the full suite.

###### EclipseLink javaagent

Because we use EclipseLink (not Hibernate), JPA weaving requires a Spring instrument javaagent
at runtime. The pom.xml already configures the Maven Surefire plugin to pass this agent
automatically when you run `mvn test` — so **`mvn test` works out-of-the-box without any manual
configuration**.

However, when running tests directly from your **IDE** (IntelliJ run config or test runner), you
must add the javaagent as a VM option yourself:

```
-javaagent:${M2_REPO}/org/springframework/spring-instrument/${spring-framework.version}/spring-instrument-${spring-framework.version}.jar
```

Replace `${M2_REPO}` with your local Maven repository path (e.g. `~/.m2/repository`) and
`${spring-framework.version}` with the actual version derived from the Spring Boot parent POM.

**How to find the current version:**
```bash
cd sabi-server && mvn help:evaluate -Dexpression=spring-framework.version -q -DforceStdout
```
> As of Spring Boot 4.2.0 this resolves to **`7.1.0`**, giving:
> ```
> -javaagent:/Users/YOU/.m2/repository/org/springframework/spring-instrument/7.1.0/spring-instrument-7.1.0.jar
> ```

You need this agent both for the Spring Boot application run-config and for the IDE test runner
config. Always verify the version after updating the Spring Boot parent in `pom.xml`.

###### Mockito javaagent (test JVM only)

Mockito's **inline mock maker** used to self-attach as a Java agent at runtime. Since JDK 21 this
prints the warning

> Mockito is currently self-attaching to enable the inline mock maker.
> This will no longer work in future releases of this JDK.

and runtime self-attachment will be disabled in a future JDK, so the agent is pre-attached
explicitly:

- **Maven (`mvn test`)**: the Surefire `argLine` in `sabi-server/pom.xml` already passes
  `-javaagent:${settings.localRepository}/org/mockito/mockito-core/${mockito.version}/…` — nothing
  to configure. `${mockito.version}` is managed by the Spring Boot parent POM (5.24.0 as of
  Spring Boot 4.2.0).
- **IDE test runner**: if you run unit tests directly from IntelliJ (not delegated to Maven), add
  the same agent as a VM option, with the concrete version:

```
-javaagent:${M2_REPO}/org/mockito/mockito-core/CURRENT_MOCKITO_VERSION/mockito-core-CURRENT_MOCKITO_VERSION.jar
```

**How to find the current version:**
```bash
cd sabi-server && mvn help:evaluate -Dexpression=mockito.version -q -DforceStdout
```
> As of Spring Boot 4.2.0 this resolves to **`5.24.0`**, giving:
> ```
> -javaagent:/Users/YOU/.m2/repository/org/mockito/mockito-core/5.24.0/mockito-core-5.24.0.jar
> ```

Unlike the spring-instrument agent, this one is only needed for **test JVMs** — Mockito is a
test-scope dependency, so the Spring Boot application run-config does not need it.

###### Test Users and FK Constraints in Repository Tests

**NEVER use hardcoded user IDs** in repository integration tests (e.g. `proposerUserId = 42`).

Sabi's integration tests run against a real MariaDB Testcontainer that starts empty. Flyway
migrations populate schema and reference data, but they do **not** create application users.
Any `INSERT` that references a non-existent `users.id` via a foreign key will fail with
`SQLIntegrityConstraintViolationException`.

**Rule: Always create the required users programmatically in `@BeforeEach` via `UserRepository`.**

```java
@Autowired
private UserRepository userRepository;

@Autowired  // needed to bypass EclipseLink L1 cache
@PersistenceContext(unitName = "sabi")
private EntityManager em;

private Long userId1;

@BeforeEach
public void setUp() {
    userId1 = createUser("mytest1@test.de", "mytestuser1");
    em.flush();
}

private Long createUser(String email, String alias) {
    UserEntity u = new UserEntity();
    u.setEmail(email);
    u.setAlias(alias);
    // … set other mandatory fields (language, validated = true, etc.) …
    return userRepository.saveAndFlush(u).getId();
}
```

###### EclipseLink L1 Cache in Repository Tests

EclipseLink maintains an **identity map (L1 cache)** per `EntityManager`. Unlike Hibernate,
`saveAndFlush()` writes to the DB but JPQL queries may still read from the cache. Symptoms:
- A freshly saved entity is not found by a subsequent `findBy` query
- Query results look stale (return old field values)

**Fix: call `em.clear()` after every `saveAndFlush()` in tests** to evict the identity map and
force the next query to hit the database:

```java
private void saveAndClear(SomeEntity entity) {
    someRepository.saveAndFlush(entity);
    em.clear();
}
```

##### Preparing your production and IDE environment

Because of EclipseLink we use runtime weaving, so the Java agents from *EclipseLink javaagent*
and *Mockito javaagent (test JVM only)* matter when you configure IntelliJ. Which agent goes
where:

| Run configuration | Java agents needed (VM options) |
|---|---|
| `mvn test` (Surefire forks) | none — both agents are already in the Surefire `argLine` of `sabi-server/pom.xml` |
| Spring Boot application run-config (IntelliJ) | spring-instrument only — see *EclipseLink javaagent* |
| IDE test runner (IntelliJ, not delegated to Maven) | spring-instrument **and** Mockito — see the two sections above |

After every Spring Boot parent upgrade, re-verify both concrete jar versions — they are tracked
by the `spring-boot-dependencies` BOM (`spring-framework.version` for spring-instrument,
`mockito.version` for Mockito) and change with the upgrade.


