# CI/CD Pipeline – Dokumentation

Die Pipeline besteht aus **vier** eigenständigen Workflows. Die Build-/Test-Workflows
sind strikt getrennt vom Security-Workflow: OWASP Dependency Checks laufen **nur**
in `security-dependency-check.yml`, die Build-/Test-Workflows machen keine NVD-Downloads
und brauchen kein `NVD_API_KEY`.

| Workflow | Branch | Trigger | Testumfang | Zweck |
|---|---|---|---|---|
| `ci-fast.yml` | `develop` | Push, PR → `develop` | DeveloperTestSuite + ServiceTestSuite (ein Maven-Call), CAPTCHA, Kompilation aller Module | Schnelles Feedback bei jedem Push/PR – läuft ohne Docker |
| `ci-nightly.yml` | `develop` (explizit ausgecheckt) | Schedule: täglich 02:30 UTC, `workflow_dispatch` (manual) | ModuleTestSuite + IntegrationTestSuite (getrennte Calls), CAPTCHA, Docker/Testcontainers | Aufwendige Integrationstests zu ruhiger Tageszeit + manuell jederzeit |
| `ci-main.yml` | `main` | Push, PR → `main` | Vollständiges `mvn test` (alle vier Kategorien, jede Klasse einmal), CAPTCHA, Kompilation aller Module | Vollständige Qualitätsschranke für `main` |
| `security-dependency-check.yml` | wählbar: `develop` (Default) / `main` | Schedule: montags 06:00 UTC, `workflow_dispatch` (mit Branch-Auswahl) | OWASP Dependency Check für captcha, sabi-boundary, sabi-server, sabi-webclient, sabi-database | Vulnerability-Scan (CVSS-Schwelle 7) ohne Testlauf |

Zusätzlich existiert unverändert `codeql-analysis.yml` (CodeQL-Scan auf `main`,
donnerstags 18:23 UTC) – sie wird von dieser Umstellung nicht berührt.

Details zu Testkategorien und Maven-Aufrufen: `TEST_ARCHITECTURE.md`
(Single Source of Truth).

---

## A. `ci-fast.yml` – Fast Feedback auf `develop`

**Trigger:** Push auf `develop`, Pull Requests mit Zielbranch `develop`.

**Ablauf (ein Job, sequenziell):**
1. CAPTCHA-Tests (`cd captcha && mvn -B test`)
2. `sabi-boundary` lokal installieren (`mvn -B install`) – **erforderlich**, weil
   `sabi-server` und `sabi-webclient` den Artifact `de.bluewhale:sabi-boundary`
   aus `~/.m2` auflösen, nicht aus einem Reactor-Build.
3. SABI-Server Fast Suites in **einem** Maven-Aufruf:
   `mvn -B test "-Dtest=DeveloperTestSuite,ServiceTestSuite" -Dsabi.surefire.forkCount=2`
   – beide Suiten sind ohne Docker ausführbar (reine Unit-/Mockito-Tests).
4. `sabi-webclient` kompilieren (`mvn -B compile`).
5. DevOps-Helper `devops/GenericPiMetricsEndpoint` kompilieren.

**Concurrency:** `cancel-in-progress: true` – neue Pushes auf denselben Branch
ersetzen den laufenden Lauf (schnellerer Feedback, keine redundanten Runs).

**Timeout:** 25 min.

## B. `ci-nightly.yml` – Nightly Integration auf `develop`

**Trigger:**
- `schedule`: täglich **02:30 UTC** (`cron: '30 2 * * *'`)
- `workflow_dispatch`: manueller Start über die Actions-Oberfläche.

**Wichtig – Branch-Auswahl:** GitHub startet geplante Workflows immer auf dem
Default-Branch (bzw. dessen Workflow-Definition). Der Checkout ist daher
explizit auf `ref: develop` gepinnt: **Sowohl Schedule- als auch manuelle
Läufe testen immer den aktuellen develop-Stand.**

**Manuell starten:** Actions → *CI – Nightly Integration (develop)* →
*Run workflow*. Braucht keinen Branch-Input, keine Commits.

**Ablauf (drei parallele Jobs):**
1. `CAPTCHA Tests (develop)`: CAPTCHA-Tests (`cd captcha && mvn -B test`),
   Timeout 10 min.
2. `Module API Tests (develop)`: Docker-Sanitätscheck + Pre-Pull des gepinnten
   MariaDB-Images, `sabi-boundary` lokal installieren, dann
   `mvn -B test "-Dtest=ModuleTestSuite" -Dsabi.surefire.forkCount=2 -Dsurefire.timeout=2700`
   (15 Klassen, echter Spring-Web-Context + ein MariaDB-Testcontainer je Fork),
   Timeout 60 min.
3. `Integration Tests (develop)`: wie 2., mit
   `mvn -B test "-Dtest=IntegrationTestSuite" -Dsabi.surefire.forkCount=2 -Dsurefire.timeout=2700`
   (37 Klassen, echte MariaDB/EclipseLink/Flyway via Docker), Timeout 60 min.

**Warum parallele Jobs (Stand 2026-12-27)?** Im alten Einzel-Job hat die
ModuleTestSuite allein das komplette 60-min-Budget aufgebraucht (Run #1: nach
58 min noch aktiv, Job vom Timeout gekillt) – die IntegrationTestSuite kam nie
zur Ausführung. Parallele Jobs entkoppeln die Suiten: Wall-Clock = längster
Job, und eine hängende Suite verhungert die andere nicht mehr. Jeder Fehlschlag
bleibt im Log eindeutig einem Job zugeordnet.

**Hang-Guard:** `-Dsurefire.timeout=2700` beendet einen forkten Test-JVM, der
nach 45 min nicht fertig ist, mit explizitem "There was a timeout in the
fork"-Buildfehler (mit Surefire 3.7.0 verifiziert) – statt still das
Job-Timeout zu fressen. Bei Fehlschlag werden Surefire-Reports plus
`docker ps`/`docker images`-Zustand als Artefakt (30 Tage) hochgeladen, damit
die Hang-Analyse an den Surefire-Reports möglich ist (welche Klassen liefen,
welche nie).

**Docker/Testcontainers:** Die `ubuntu-latest`-Runner haben Docker Engine
vorinstalliert und laufen. Testcontainers (MariaDB 12.2.2, gepinnt in
`util.TestContainerVersions`) funktioniert ohne zusätzliche Schritte; der im Pom
gesetzte `TESTCONTAINERS_DOCKER_SOCKET_OVERRIDE=/var/run/docker.sock` ist der
korrekte Pfad dort. Das große MariaDB-Image wird zusätzlich pro Job vorab
gepullt (Pre-Pull), damit ein langsamer Pull nicht mitten im getimten Testlauf
passiert – das Image-Tag in der Workflow-Datei muss mit
`util.TestContainerVersions` synchron gehalten werden.

**Concurrency:** `cancel-in-progress: false` – Nightly-Runs sollen zu Ende laufen;
die Job-Timeouts (10/60/60 min) + Fork-Timeout garantieren, dass auch steckende
Läufe spätestens nach ~55 min enden.

## C. `ci-main.yml` – Qualitätsschranke auf `main`

**Trigger:** Push auf `main`, Pull Requests mit Zielbranch `main`.

**Ablauf (ein Job):**
1. Docker-Sanitätscheck + Pre-Pull des gepinnten MariaDB-Images
2. CAPTCHA-Tests
3. `sabi-boundary` lokal installieren
4. **Vollständige Suite:** `cd sabi-server && mvn -B test -Dsabi.surefire.forkCount=2 -Dsurefire.timeout=2700`
   – alle 62 Test-Klassen, jede genau einmal, alle vier Kategorien
   (`mvn test` = Full Suite nach TEST_ARCHITECTURE.md §3)
5. `sabi-webclient` + GenericPiMetricsEndpoint kompilieren

**Hang-Guard:** wie `ci-nightly.yml` – `-Dsurefire.timeout=2700` beendet einen
forkten Test-JVM nach 45 min mit explizitem Fehler; bei Fehlschlag werden
Surefire-Reports + `docker ps`/`docker images`-Zustand als Artefakt (30 Tage)
hochgeladen (`main-full-suite-diagnostics-<run_id>`).

**Kein OWASP-Check hier** – siehe `security-dependency-check.yml` unten.
**Concurrency:** `cancel-in-progress: false` (Quality Gate – Läufe sollen zu Ende laufen);
Timeout: 60 min.

## D. `security-dependency-check.yml` – OWASP Dependency Check (eigenständig)

**Trigger:**
- `schedule`: **montags 06:00 UTC** (`cron: '0 6 * * 1'`) → prüft immer `develop`.
- `workflow_dispatch`: manueller Start **mit Branch-Auswahl**
  (`develop` | `main`, Default: `develop`).

**Manuell starten (z. B. nach Dependency-Versionserhöhung):**
Actions → *Security – OWASP Dependency Check* → *Run workflow* → Branch wählen.
Kein Push oder Commit erforderlich. Der gewählte Workflow-Branch wird **explizit
ausgecheckt** (Schedule läuft auf dem Default-Branch, daher Pinning `ref`).

**Geprüfte Module:** captcha, sabi-boundary, sabi-server, sabi-webclient,
sabi-database – dieselbe Abdeckung wie in der alten `maven.yml`.
Das DevOps-Helper `devops/GenericPiMetricsEndpoint` wurde dort nur kompiliert
und nie OWASP-geprüft; es wird auch hier nicht geprüft.

**Ablauf (ein Job):**
1. `sabi-boundary` lokal installieren (damit `sabi-server` mit der
    aktuellen Boundary-Version kompiliert).
2. Pro Modul: `mvn -B verify -P owasp-check -DskipTests` – ein eigener
    Schritt pro Modul, damit bei Fehlschlag (CVSS ≥ 7) eindeutig das
    betroffene Modul im Log steht. Suppression-Dateien und CVSS-Schwelle
    (`failBuildOnCVSS=7`) bleiben unverändert in den Pom-Profilen `owasp-check`.
3. Am Ende: Artifact `owasp-dependency-reports` mit allen
    `target/dependency-check-report.html` (14 Tage Aufbewahrung, wird
    auch bei Fehlschlag hochgeladen).
**Fehler:** Bei CVSS ≥ 7 schlägt der jeweilige Maven-Call fehl, und damit der
Workflow-Branch auf Workflow (rot). Der `NVD_API_KEY` wird **nie** in Logs ausgegeben.

---

## Benötigte GitHub Secrets

| Secret | Funktion | Wer benötigt es |
|--------|-------------|---------------|
| `NVD_API_KEY` | API-Key für die NVD (National Vulnerability Database) | **nur** `security-dependency-check.yml` |

> **OSS Index deaktiviert (Stand: April 2026)**
> Sonatype OSS Index migriert am **28.04.2026** zu Sonatype Guide. Das OWASP
> `dependency-check-maven` Plugin unterstützt den neuen Endpunkt noch nicht. Der
> `ossIndexAnalyzerEnabled`-Parameter ist daher in allen `pom.xml` auf `false` gesetzt.
> Die NVD (National Vulnerability Database) ist die primäre CVE-Datenquelle und ausreichend.
> Nach der vollständigen Migration kann OSS Index / Sonatype Guide wieder aktiviert werden –
> dann wird ein weiterer Secret (`SONATYPE_GUIDE_TOKEN`) benötigt.

Die Build-/Test-Workflows (ci-fast, ci-nightly, ci-main) brauchen **keine** Secrets.

---

## Lokale Entwicklungsumgebung einrichten

Damit lokal und in der Pipeline **identisch** gearbeitet wird, werden dieselben Credentials
als Shell-Umgebungsvariablen gesetzt (relevant für lokale OWASP-Checks via Profil
`owasp-check`).

### 1. Umgebungsvariablen in `~/.zshrc` eintragen

```zsh
# ── OWASP Dependency Check ──────────────────────────────────────────
# NVD API Key – pom.xml liest via ${env.NVD_API_KEY}, kein -D nötig
export NVD_API_KEY="<dein-nvd-api-key>"

# Variablen auch für GUI-Apps (IntelliJ via Dock/Launchpad) bereitstellen.
# launchctl setenv wird bei jeder neuen Terminal-Session ausgeführt.
launchctl setenv NVD_API_KEY "$NVD_API_KEY"
# ────────────────────────────────────────────────────────────────────
```

Danach Terminal neu starten oder `source ~/.zshrc` ausführen und prüfen:
```zsh
launchctl getenv NVD_API_KEY         # muss API-Key ausgeben
```

### 2. IntelliJ (neu) starten

Die `.zshrc` setzt die Variablen über `launchctl setenv`, damit auch GUI-Apps (Dock/Launchpad)
sie sehen. Da die `pom.xml` den NVD-Key direkt via `${env.NVD_API_KEY}` aus der
Prozess-Umgebung liest, wird kein `MAVEN_OPTS` benötigt.

> ⚠️ **Wichtig:** Ein bereits laufender IntelliJ-Prozess bekommt **keine** neuen `launchctl`-Vars
> injiziert. IntelliJ muss **nach** dem ersten Ausführen von `~/.zshrc` (oder nach einer
> Systemanmeldung) einmal **komplett neu gestartet** werden.

Prüfen, ob `launchctl` die Var korrekt hält:
```zsh
launchctl getenv NVD_API_KEY         # muss API-Key ausgeben
```

Ist der Wert leer → erst `source ~/.zshrc` ausführen, dann IntelliJ starten.

---

## OWASP Dependency Check lokal ausführen

Der Check ist hinter dem Maven-Profil `owasp-check` geschützt und läuft **nicht** bei normalen
Build-/Test-Aufrufen. Da die `pom.xml` den NVD-Key direkt über `${env.NVD_API_KEY}` aus der
Umgebung liest, reicht im Terminal:

```zsh
# Beispiel sabi-boundary
cd sabi-boundary
mvn verify -P owasp-check

# Alle Module nacheinander (aus dem Repo-Root)
for module in captcha sabi-boundary sabi-server sabi-webclient sabi-database; do
  echo "=== OWASP Check: $module ==="
  (cd $module && mvn verify -P owasp-check)
done
```

> **Voraussetzung:** Die Umgebungsvariable `NVD_API_KEY` muss im aktuellen Terminal gesetzt
> sein (wird via `~/.zshrc` exportiert).
> Prüfen: `launchctl getenv NVD_API_KEY` – muss API-Key ausgeben.

---

## Funktionsweise der Credential-Auflösung

```
┌─────────────────────────────────────────────────────┐
│                    NVD_API_KEY                      │
├──────────────────────┬───────────────────────────────┤
│ Lokal                │ GitHub Actions                │
│ ~/.zshrc             │ secrets.NVD_API_KEY           │
│ export NVD_API_KEY=… │ → env: NVD_API_KEY            │
│ launchctl setenv …   │ (nur Security-Workflow)       │
└──────────┬────────────┴───────────────┬─────────────┘
           │                            │
           ▼                            ▼
    Prozess-Umgebung (env)
           │
           ▼
pom.xml <properties>:  <nvd.api.key>${env.NVD_API_KEY}</nvd.api.key>
           │
           ▼
Plugin-Config:  <nvdApiKey>${nvd.api.key}</nvdApiKey>
           │
           ▼
dependency-check-maven → NVD API ✅
```

---

## Warum der OWASP Check ein eigenes Profil ist

Der OWASP Dependency Check lädt beim ersten Aufruf die komplette NVD-Datenbank herunter
(mehrere Minuten). Damit er nicht bei jedem normalen `mvn compile` / `mvn test` läuft, ist
er in allen Modulen hinter dem Profil `owasp-check` geschützt:

```
Normaler Build:   mvn compile              → kein OWASP Check
OWASP explizit:   mvn verify -P owasp-check → OWASP Check läuft
```

In der Pipeline wird der Check **nur** im eigenständigen `security-dependency-check.yml`
ausgeführt (wöchentlich montags 06:00 UTC + manuell). Die Build-/Test-Workflows
(ci-fast, ci-nightly, ci-main) enthalten **keine** OWASP-Schritte mehr.

---

## Caches und Ressourcen

### Maven-Cache (alle vier Workflows, identisch)

| Cache | Pfad | Key |
|---|---|---|
| Maven-Repository | `~/.m2/repository` | `${{ runner.os }}-maven-${{ hashFiles('**/pom.xml') }}`, Restore-Key `${{ runner.os }}-maven-` |
| OWASP / NVD-Daten (nur Security-Workflow) | `.dependency-check` | `${{ runner.os }}-owasp-nvd` |

`DEPENDENCY_CHECK_DATA_DIRECTORY` ist im Security-Workflow auf
`${{ github.workspace }}/.dependency-check` gesetzt – damit wird der NVD-Cache
zwischen Läufen (wöchentlich, manuell) wiederverwendet und der teure
Datenbank-Download
entfällt ab dem zweiten Lauf.

### Test-Parallelisierung (forkCount)

- **Lokal:** Default im `sabi-server/pom.xml`: `sabi.surefire.forkCount=6`
  (12-GB-Colima-VM, gemessen grün). Heap-Cap `-Xmx2g` / Metaspace `1g` bleibt überall identisch.
- **CI:** Die Workflows geben explizit `-Dsabi.surefire.forkCount=2` an, weil
  GitHub-hosted Runner nur 2 vCPU / 7 GB RAM haben. Details + Begründung:
  `TEST_ARCHITECTURE.md` §5.

### Timeouts und Concurrency

| Workflow | `timeout-minutes` | Concurrency-Gruppe | `cancel-in-progress` |
|---|---|---|---|
| ci-fast | 25 | `ci-fast-${{ github.workflow }}-${{ github.ref }}` | true |
| ci-nightly | 10 (captcha) / 60 (module) / 60 (integration) – parallele Jobs | `ci-nightly-develop` | false |
| ci-main | 60 | `ci-main-${{ github.workflow }}-${{ github.ref }}` | false |
| security-dependency-check | 60 | `security-dependency-check-${branch}` | false |

Rationale: Fast-Feedback-Läufe dürfen durch neuere Pushes ersetzt werden;
Nightly-, Main- und Security-Läufe sollen zu Ende laufen und verlässliche Resultate liefern.

### Permissions

Alle Workflows deklarieren `permissions: contents: read` (Minimum für Checkout);
keine Workflow braucht Schreibrechte auf den `GITHUB_TOKEN`.

---

## OSS Index / Sonatype Guide – Roadmap

| Datum | Status |
|-------|--------|
| bis 28.04.2026 | OSS Index unter `ossindex.sonatype.org` (alt) |
| ab 28.04.2026 | Migration zu **Sonatype Guide** abgeschlossen |
| offen | OWASP Plugin mit Sonatype Guide Unterstützung |

Sobald das `dependency-check-maven` Plugin Sonatype Guide unterstützt:
1. `<ossIndexAnalyzerEnabled>false</ossIndexAnalyzerEnabled>` aus allen `pom.xml` entfernen
2. Sonatype Guide Token als `SONATYPE_GUIDE_TOKEN` in GitHub Secrets hinterlegen
3. Security-Workflow und `pom.xml` entsprechend aktualisieren
