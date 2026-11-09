import Foundation
import GRDB

/// `RowMappable` conformance for every domain model that exposes `init(row:)`.
/// Declared here (instead of on each type) so the model files stay focused on
/// their data + validation.
extension Tank: RowMappable {}
extension Fish: RowMappable {}
extension FishSizeEntry: RowMappable {}
extension Coral: RowMappable {}
extension CoralGrowthEntry: RowMappable {}
extension CoralPolypEntry: RowMappable {}
extension Invertebrate: RowMappable {}
extension WaterSensitivity: RowMappable {}
extension Measurement: RowMappable {}
extension AquariumEvent: RowMappable {}
extension Dosing: RowMappable {}
extension Maintenance: RowMappable {}
extension PlagueRecord: RowMappable {}
extension Treatment: RowMappable {}
extension UnitRef: RowMappable {}
extension ParameterRef: RowMappable {}
extension CatalogueEntry: RowMappable {}
