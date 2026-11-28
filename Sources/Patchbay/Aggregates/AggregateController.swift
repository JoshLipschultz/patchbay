import Foundation
import Observation
import RoutingKit
import SwiftUI

/// Creating, editing and removing aggregate devices.
///
/// STUB from the foundation pass. The aggregates workstream replaces this file and owns this
/// folder, plus Sources/RoutingKit/Aggregates.swift and Sources/RoutingKitHAL/HALAggregates.swift.
@MainActor
@Observable
final class AggregateController {
    init(store: RoutingStore, settings: AppSettings) {}
}

/// Detail for an aggregate device selected in the sidebar.
struct AggregateDetailView: View {
    let deviceID: DeviceID

    var body: some View {
        ContentUnavailableView("Aggregate", systemImage: "square.stack.3d.up", description: Text("Not built yet."))
    }
}

/// Creating a new aggregate.
struct NewAggregateView: View {
    var body: some View {
        ContentUnavailableView("New aggregate", systemImage: "plus.square.on.square", description: Text("Not built yet."))
    }
}
