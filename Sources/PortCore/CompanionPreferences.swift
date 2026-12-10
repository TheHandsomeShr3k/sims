import Foundation

public struct CompanionPreferences: Codable, Equatable, Sendable {
    public var schema = 1
    public var revision = UUID().uuidString
    public var displayRevision = "00000000-0000-0000-0000-000000000000"
    public var phoneSize = 0.0
    public var padSize = 0.0
    public var sensitivity = 1.0
    public var zoom = 1.0
    public var rotation = 1.0
    public var rightClick = true
    public var holdSeconds = 0.6
    public init() {}
    public func validate() throws {
        guard schema == 1, UUID(uuidString: revision) != nil, UUID(uuidString: displayRevision) != nil,
              [phoneSize, padSize].allSatisfy({ $0 == 0 || (0.75...1.2).contains($0) }),
              [sensitivity, zoom, rotation].allSatisfy({ $0.isFinite && (0.25...3).contains($0) }),
              holdSeconds.isFinite, (0.3...1.5).contains(holdSeconds) else {
            throw PortError.invalid("Ungültige Bildschirm- oder Touch-Einstellungen.")
        }
    }
    public func data() throws -> Data { try validate(); return try JSONEncoder().encode(self) }
}
