import Foundation

/// A local presentation preference, not a move or a change to the signed-in account.
public struct ProfileArchive: Sendable {
    public private(set) var keys: Set<String>

    public init(keys: Set<String> = []) { self.keys = keys }

    public func contains(_ key: String?, current: Bool = false) -> Bool {
        guard !current, let key else { return false }
        return keys.contains(key)
    }

    public mutating func set(_ key: String, archived: Bool) {
        if archived { keys.insert(key) } else { keys.remove(key) }
    }

    static func key(_ value: String) -> String {
        SHA256.hex(Data(value.utf8))
    }
}

extension Slot {
    public func archiveKey(_ provider: ProviderID) -> String {
        ProfileArchive.key("desktop/\(provider.rawValue)/\(addedAt.bitPattern)/\(account)")
    }
}
