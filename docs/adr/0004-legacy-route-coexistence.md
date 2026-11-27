# ADR-0004: Legacy-Routen-Koexistenz (Dual-Registration + Deprecation-Signalling)

**Status:** Accepted (2026-11-27)
**Spec:** `specs/008-native-ios-client` (A6, FR-041…FR-045) · **Konstitution:** III (Kompatibilität), VII

## Kontext

Alle bestehenden REST-Endpoints sind unversioniert (`api/tank`, `api/fish`, …).
Der bestehende Webclient (PrimeFaces/JSF) ist der Referenz-Consumer und muss
zu 100 % weiterlaufen (SC-006, FR-042). Gleichzeitig braucht der iOS-Client
eine explizit versionierte API (`/api/v1/…`) mit UUID-Identität (ADR-0002).

Alternativen:
(a) **Forwarding** — Legacy-Pfade leiten per Servlet-Filter/Redirect auf die
v1-Routen weiter. (b) **Separate Legacy-Controller** — alte Pfade bekommen
eigene, parallel gewartete Handler. (c) **Dual-Registration desselben Handlers**
auf beiden Pfaden. (d) Header-basiertes Versioning.

## Entscheidung

**Dual-Registration desselben Handlers auf beiden Pfaden (Variante c):**

1. **Ein Handler, zwei Pfade:** Jeder Entity-Controller trägt
   `@RequestMapping({"api/xxx", "api/v1/xxx"})` (bzw. methodenweise beide
   Pfade). Es gibt **einen** Codepfad pro Operation — Legacy und v1 können
   nicht divergieren. Path-Variablen sind `String` und werden zentral über
   `DualIds.requirePk(...)` aufgelöst (ADR-0002): numeric = Fast Path,
   UUID = Index-Lookup.
2. **Deprecation-Signalling (FR-043):** `DeprecationHeaderFilter`
   (Servlet-Filter, `Ordered -200`, also **vor** der Security-Kette — 401/403
   tragen die Header ebenfalls) setzt auf jede unversionierte `/api/**`-Antwort:
   - `Deprecation: true`
   - `Sunset: Sun, 31 Dec 2027 23:59:59 GMT`
   `/api/v1/**` bleibt davon ausgenommen. Die Header sind advisory; der
   bestehende Webclient ignoriert sie.
3. **Byte-Kompatibilität (SC-006):** Legacy-Verträge bleiben exakt erhalten —
   inklusive idiosynkratischer Verträge wie dem 401 + leere Liste bei
   malformed ID in `MeasurementController` (UUID-Auflösung ist dort ein
   Fallback im bestehenden `NumberFormatException`-Catch, keine neue
   400-Semantik).
4. **Security & Doku:** `WebSecurityConfig` deckt beide Pfade ab
   (`/api/admin/**` **und** `/api/v1/admin/**` → `hasRole("ADMIN")`).
   springdoc liefert **ein Dokument pro Version** plus Root-Index (FR-044):
   `/v3/api-docs/v1`, `/v3/api-docs/v1/sync`, `/v3/api-docs/legacy`
   (unversioniert, als deprecated markiert), `swagger-config` als Index.
5. **Sunset-Disziplin (FR-045):** Die unversionierten Routen werden erst nach
   Ablauf des dokumentierten Sunset-Datums entfernt — und nur, wenn kein
   Consumer sie mehr nutzt. Der Alias-Layer (ADR-0002) fällt dann mit ihnen weg.

**Nicht versioniert** (bewusst): `auth`, `stats`, `motd`, `aquarium_iot`,
`plagues`, `units`, `userprofile` — sie haben keine Entity-ID-Path-Variablen
und damit keinen UUID-Migrationsbedarf.

## Konsequenzen

**Positiv:**
- Webclient läuft unverändert weiter; Regression bleibt 100 % grün (SC-006).
- Keine Drift zwischen Legacy und v1 — ein Bugfix wirkt auf beiden Pfade.
- Standardisierte Deprecation-Header machen den Sunset für alle Consumer
  maschinenlesbar.

**Negativ / Risiken:**
- Die OpenAPI-Surface verdoppelt sich (legacy + v1) — durch die getrennten
  Dokumente kontrolliert, aber doppelt zu pflegen.
- Dual-Registration ist auf die Migrationsphase begrenzt: nach dem Sunset
  müssen Legacy-Pfade, Alias-Layer und Filter-Logik gemeinsam entfernt werden
  (ein Follow-up-Milestone, nicht Teil dieses Features).
- Forwarding (Variante a) wäre weniger Code gewesen, hätte aber die
  Legacy-Verträge (Statuscodes, Header, Fehlerformate) nicht exakt erhalten
  können — SC-006 verlangt Byte-Kompatibilität, nicht nur Funktionsäquivalenz.

**Abhängige ADRs:** 0002 (Alias-Layer als Brücke zwischen den ID-Räumen),
0001 (v1-Endpunkte des Sync-Protokolls sind Teil der versionierten API).
