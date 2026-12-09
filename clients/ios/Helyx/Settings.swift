import Foundation

/// The server that the app uses.
enum ServerSettings: Equatable {
    /// A local server: an IP address, as the bindings parse it; a port of 1
    /// to 65535; and the token of the handshake, where an empty token is no
    /// proof.
    case local(address: String, port: UInt16, token: String)
    /// A server that a pairing link paired this app with: the name of the
    /// pairing, whose state (the address, the pin, and the key) is in the
    /// Keychain (`KeychainPairing`).
    case paired(name: String)

    init(address: String, port: UInt16, token: String) {
        self = .local(address: address, port: port, token: token)
    }
}

/// Where the settings live between launches: the address, the port, and the
/// name of a pairing in `UserDefaults`; the token and the state of a pairing
/// in the Keychain (`docs/features/ios-app.md`, "Ownership").
enum SettingsStorage {
    private static let addressKey = "server.address"
    private static let portKey = "server.port"
    private static let pairedKey = "server.paired"

    static func load() -> ServerSettings? {
        let defaults = UserDefaults.standard
        if let name = defaults.string(forKey: pairedKey) {
            return .paired(name: name)
        }
        guard
            let address = defaults.string(forKey: addressKey),
            let port = UInt16(exactly: defaults.integer(forKey: portKey)),
            port != 0,
            let data = Keychain.load(),
            let token = String(data: data, encoding: .utf8)
        else { return nil }
        return .local(address: address, port: port, token: token)
    }

    /// False when the token was not kept, so the next launch asks again. The
    /// state of a pairing is saved by the pairing itself, at its welcome.
    static func save(_ settings: ServerSettings) -> Bool {
        let defaults = UserDefaults.standard
        switch settings {
        case let .local(address, port, token):
            defaults.removeObject(forKey: pairedKey)
            defaults.set(address, forKey: addressKey)
            defaults.set(Int(port), forKey: portKey)
            return Keychain.save(Data(token.utf8))
        case let .paired(name):
            defaults.set(name, forKey: pairedKey)
            return true
        }
    }
}

/// The states of the pairings in the Keychain, one item for each name: the
/// bindings save the state at the welcome of a pairing, and load it to check
/// that a new link does not take the name of another server.
final class KeychainPairing: PairingStorage, Sendable {
    static func account(_ name: String) -> String {
        "pairing.\(name)"
    }

    /// The saved state of the pairing `name`, as the bytes that
    /// `Connection.paired` takes.
    static func state(_ name: String) -> Data? {
        Keychain.load(account: account(name))
    }

    func save(state: Data) throws {
        struct Named: Decodable { let name: String }
        guard
            let name = try? JSONDecoder().decode(Named.self, from: state).name,
            Keychain.save(state, account: Self.account(name))
        else {
            throw NetError.Invalid(reason: "the pairing was not saved in the Keychain")
        }
    }

    func load(name: String) throws -> Data? {
        Self.state(name)
    }
}
