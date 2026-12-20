import Foundation

/// Upper bounds on each discontinuity group and on the combined removed time
/// relative to retained programme time. No setting can relax the hard ceilings.
public struct VodHLSAutomaticThresholds: Codable, Equatable, Sendable {
    public let maximumGroupSeconds: Double
    public let maximumRemovedFraction: Double

    public init(maximumGroupSeconds: Double = 30, maximumRemovedFraction: Double = 0.05) throws {
        guard maximumGroupSeconds.isFinite, maximumGroupSeconds > 0, maximumGroupSeconds <= 60,
              maximumRemovedFraction.isFinite, maximumRemovedFraction > 0, maximumRemovedFraction <= 0.10
        else { throw VodPlayerError.invalidRule }
        self.maximumGroupSeconds = maximumGroupSeconds
        self.maximumRemovedFraction = maximumRemovedFraction
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(maximumGroupSeconds: container.decode(Double.self, forKey: .maximumGroupSeconds),
                      maximumRemovedFraction: container.decode(Double.self, forKey: .maximumRemovedFraction))
    }
}
