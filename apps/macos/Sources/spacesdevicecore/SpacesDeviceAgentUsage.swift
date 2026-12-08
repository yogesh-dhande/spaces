import Foundation
import spacesterminalcore

/// Device API result payload of `readAgentUsage`: every reading the device has, at most one per agent.
/// An agent with no reading (not installed, not signed in, no subscription window reported) is absent.
public struct SpacesDeviceAgentUsageResult: Codable, Sendable, Equatable {
    public let readings: [AgentUsageReading]

    public init(readings: [AgentUsageReading]) { self.readings = readings }

    /// Readings naming an agent this build does not know are dropped (see `SkippingUnreadableList`).
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        readings = try container.decodeSkippingUnreadable(AgentUsageReading.self, forKey: .readings)
    }
}
