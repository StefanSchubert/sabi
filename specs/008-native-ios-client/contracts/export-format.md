# Contract: AI-JSON Export/Import Format (spec 001 reuse)

**Status**: the portable file format for export/recovery (FR-007/FR-055/FR-056) is the **existing AI-JSON export format** (Clarifications 2026-11-07, R10) — one canonical data representation shared by webclient and iOS app; no second format language is introduced.

## 1. Document shape (existing, `sabi-boundary` model)

Top-level document = `ReefDataExportTo`:

```json
{
  "_meta": {
    "exportedAt": "2026-11-07T12:00:00Z",
    "sabiSchemaVersion": "2.0",
    "description": "Sabi reef data export for AI context"
  },
  "aquariums": [ { "…": "AquariumExportTo with nested sub-data" } ]
}
```

- `_meta` (`ExportMetaTo`): `exportedAt` (ISO-8601 UTC), `sabiSchemaVersion` (format version — the **only** version marker of the file), fixed English `description`.
- `aquariums[]` (`AquariumExportTo`): the aquarium's fields plus **nested** sub-data:
  - `measurements[]` (`MeasurementExportTo`)
  - `plagueRecords[]` (`PlagueRecordExportTo`) and nested `treatments[]` (`TreatmentExportTo`)
  - `fish[]` (`FishExportTo`) with nested size/role history (`FishSizeHistoryExportTo`, `FishRoleExportTo`)
  - `corals[]` (`CoralExportTo`) with nested growth/polyp history (`CoralGrowthHistoryExportTo`, `CoralPolypConditionExportTo`)
  - `invertebrates[]` (`InvertebrateExportTo`) with water-sensitivity data
  - `events[]` (`EventExportTo`)
  - `dosings[]` (`DosingExportTo`, incl. `RegularIntervalExportTo`)
  - `maintenance` (`MaintenanceExportTo` + `MaintenanceEventRecordExportTo`)
  - activated-carbon settings (`ActivatedCarbonExportTo`)

## 2. Coverage verification (spec Assumptions — verified in plan phase)

All core data types maintained by the app are covered (checked against `sabi-boundary/.../model/AquariumExportTo.java`):

| App data type (FR-001) | Export DTO | Covered |
|---|---|---|
| Aquariums/tanks | `AquariumExportTo` | ✅ |
| Fish + size/role history, departure | `FishExportTo`, `FishSizeHistoryExportTo`, `FishRoleExportTo` | ✅ |
| Corals + growth/polyp history, departure | `CoralExportTo`, `CoralGrowthHistoryExportTo`, `CoralPolypConditionExportTo` | ✅ |
| Invertebrates + water sensitivity | `InvertebrateExportTo` | ✅ |
| Measurements | `MeasurementExportTo` | ✅ |
| Events/observations | `EventExportTo` | ✅ |
| Dosing & maintenance | `DosingExportTo`, `MaintenanceExportTo`, `MaintenanceEventRecordExportTo` | ✅ |
| Plague records + treatments | `PlagueRecordExportTo`, `TreatmentExportTo` | ✅ |
| Profile | — (account attribute, synced via the sync service per FR-011; not part of the portable file) | ➖ by design |

## 3. Versioning & M0 consequence

- `sabiSchemaVersion` is the format's version axis, **independent** of the REST API and sync protocol versions (issue §5). Currently `"1.1"` (`ReefDataExportTo.SCHEMA_VERSION`).
- **After the M0 UUID migration**: entity `id` fields in the document carry UUIDs instead of numeric IDs → breaking change for consumers → bump to `"2.0"`.
- **Import compatibility window**: the importer MUST accept both `1.x` (numeric IDs) and `2.x` (UUID) documents; on import, numeric-ID documents are mapped to UUIDs via the dual-ID alias mapping. This keeps files exported before M0 importable after it (and vice versa).

## 4. App-side contract rules (FR-055/FR-056)

1. **Export** writes the complete local dataset (all domain tables of data-model.md §1.2) into this shape; `_meta.exportedAt` is the export time, `sabiSchemaVersion` the current format version.
2. **Import** is idempotent and resumable (FR-056): an interrupted import can be retried without duplication or corruption — import runs in transactions per aquarium; already-imported UUIDs are skipped (upsert by `uuid`).
3. **Verification**: after import, per-category record counts are shown to the user (US6 AS2) — the same counts the exporter recorded in `_meta`-adjacent summary data.
4. **No sync side effects**: importing a file never enqueues outbox records automatically; the user decides whether to sync (the data is local until synced, per offline-first).
