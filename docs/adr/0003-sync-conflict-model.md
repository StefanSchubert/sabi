# ADR-0003: Sync-Konfliktmodell (C1/C2/C3, kein universelles LWW)

**Status:** Accepted (2026-11-27)
**Spec:** `specs/008-native-ios-client` (A5, FR-033…FR-037) · **Konstitution:** VII

## Kontext

Offline-first mit mehreren Clients pro Account erzeugt parallele Änderungen
an denselben Entitäten. Das Offene Problem (Issue §4.3): Zwei unabhängig
erstellte Messungen sind **zwei verschiedene Records**, keine kollidierenden
Modifikationen — ein universelles Last-Write-Wins würde entweder offline
erstellte Daten still verschwinden lassen oder die Nutzung unbrauchbar machen.
Umgekehrt dürfen Masterdaten (Bestandslisten, Aquarien) nicht still
überschrieben werden — das wäre Korruption des wissenschaftlichen Datensatzes.

Alternativen: (a) universelles LWW, (b) Feld-Level-CRDT, (c) Klassifikation
mit automatischem Merge für additive Fälle und user-assistierter Auflösung
für echte Kollisionen.

## Entscheidung

**Drei Konfliktklassen mit unterschiedlicher Behandlung — kein universelles LWW:**

| Klasse | Beispiel | Erkennung | Auflösung |
|--------|----------|-----------|-----------|
| **C1 — additive Records** | Zwei Devices erstellen je eine Messung | gleicher Entitätstyp, **verschiedene stabile UUIDs** — per Definition kein Konflikt | **Automatischer Merge (Union)**, keine User-Interaktion. C1 hat bewusst keinen Wire-Wert in `SyncConflictClass`. |
| **C2 — parallele Modifikation derselben Entität** | App ändert Fischgröße, Webclient ändert Notizen am selben Fisch | gleiche UUID, `baseRevision` hinter der Live-Revision | **User-assistierte Auflösung**: Push antwortet `conflict` mit dem aktuellen Server-Dokument; beide Versionen werden nebeneinander gezeigt, User entscheidet pro Feld/Record. Bis zur Auflösung bleibt der Konflikt persistiert und wird erneut präsentiert (FR-037); der übrige Sync läuft weiter. |
| **C3 — Delete vs. Edit** | Aquarium im Webclient gelöscht, offline im App eine Messung daran angehängt | Tombstone vs. neuere Revision | **User-assistiert**, wenn auf der Gegenseite eine neuere Edit existiert (Tombstone + ausstehende Edits werden präsentiert). Ohne neuere Edit propagiert das Tombstone automatisch. |

**Implementierung (server-seitig, `PushService`):**
- Jede Outbox-Position trägt eine `baseRevision` (den Stand, den der Client
  zuletzt kannte). `baseRevision == live revision` → anwenden;
  `baseRevision` hinter der Live-Revision → **C2** (aktuelles Server-Dokument
  wird angehängt); bestehendes Tombstone + Edit des Clients → **C3**
  (Tombstone-Metadaten bzw. Live-Dokument angehängt).
- Konflikte erzeugen **keinen Zustandswechsel** auf dem Server — die Item bleibt
  im Client-Outbox mit Fehler und wird bei Bedarf erneut gepusht.
- Revisionen sind **monotone, server-autoritative Zähler** (nicht Wall-Clock),
  damit die Kollisions-Erkennung unter Clock-Skew korrekt bleibt (FR-026).
- **Kein automatisches Server-Merge:** Der Server detektiert und beantwortet,
  entscheidet aber nie selbst (FR-034/FR-035). Die einzige server-seitige
  Merge-Logik ist die Account-Linking-Merge-Review (US4), die ebenfalls nur
  Kandidaten berichtet und User-Entscheidungen anwendet (`MergeService`).

## Konsequenzen

**Positiv:**
- Offline-Nutzung bleibt unbeschränkt: additive Records (der häufigste Fall)
  brauchen keine Interaktion.
- Masterdaten sind vor stillen Überschreibungen geschützt — wissenschaftliche
  Integrität des Datensatzes bleibt gewahrt.
- Deterministisch testbar: Kollisions-Erkennung ist eine reine Funktion von
  `(baseRevision, live revision, tombstone?)` (SC-005).

**Negativ / Risiken:**
- C2/C3 erfordern User-Interaktion → Konflikte können „parken", bis der User
  sie löst; bis dahin sieht das Gerät die andere Version nicht. Akzeptiert,
  weil stille Datenkorruption das deutlich schlechtere Outcome ist.
- Kein Feld-Level-CRDT: bei C2 entscheidet der User pro Feld/Record, es gibt
  keinen automatischen Feld-Merge. Bewusste Vereinfachung — CRDTs würden die
  Kausalitäts-Garantien für ein Ein-Personen-Haushalts-Tool überdimensionieren.

**Abhängige ADRs:** 0001 (Change-Log/Revisionen als Basis), 0002 (stabile
UUIDs als Konflikt-Schlüssel).
