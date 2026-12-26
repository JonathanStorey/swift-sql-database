@testable import Database

extension Database.Context {
    /// Adds each of `targets` to the values `references` refers to, in order.
    func insert<Target: Codable & Identifiable & SendableMetatype>(_ targets: [Target], into references: @autoclosure () throws -> [Target]) throws where Target.ID: Codable {
        for target: Target in targets { try insert(target, into: try references()) }
    }
}
