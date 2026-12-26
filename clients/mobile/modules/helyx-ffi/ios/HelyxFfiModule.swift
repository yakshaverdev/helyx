import ExpoModulesCore
import Foundation
import Security

/// Thin Expo module over the UniFFI `Tunnel` of `clients/rust/ffi` (ADR 0018,
/// ADR 0019): one transport tunnel at a time, raw JSON-encoded `TunnelEvent`s
/// delivered via `onEvent`, and paired credentials stored in the iOS Keychain.
/// Wire protocol state, operations, and UI blocks live in `clients/shared/wire/`.
public final class HelyxFfiModule: Module {
  private var currentId: Int = 0
  private var tunnel: Tunnel?
  private let lock = NSLock()

  public func definition() -> ModuleDefinition {
    Name("HelyxFfi")
    Events("onEvent")

    OnDestroy {
      self.replace(connId: nil, next: nil)
    }

    AsyncFunction("connectLocal") { (connId: Int, address: String, port: Int, token: String, fallbacks: [[String: Any]]) in
      let routes = try Decode.routes(fallbacks)
      let listener = Forwarder(module: self, connId: connId)
      let next = try Tunnel.newLocal(
        address: address,
        port: try Decode.port(port),
        token: token,
        fallbacks: routes,
        listener: listener
      )
      self.replace(connId: connId, next: next)
    }

    AsyncFunction("connectPair") { (connId: Int, link: String, fallbacks: [[String: Any]]) -> String in
      let name = try pairingName(link: link)
      let routes = try Decode.routes(fallbacks)
      let next = try Tunnel.newPair(
        link: link,
        fallbacks: routes,
        storage: KeychainPairing(),
        listener: Forwarder(module: self, connId: connId)
      )
      self.replace(connId: connId, next: next)
      return name
    }

    AsyncFunction("connectPaired") { (connId: Int, name: String, fallbacks: [[String: Any]]) in
      guard let state = KeychainPairing.state(name) else {
        throw Exception(name: "NoPairing", description: "the pairing \(name) has no saved state; pair again")
      }
      let routes = try Decode.routes(fallbacks)
      let next = try Tunnel.newPaired(
        state: state,
        fallbacks: routes,
        listener: Forwarder(module: self, connId: connId)
      )
      self.replace(connId: connId, next: next)
    }

    AsyncFunction("disconnect") { (connId: Int?) in
      self.disconnectMatching(connId: connId)
    }

    AsyncFunction("forgetPairing") { (name: String) in
      Keychain.delete(account: KeychainPairing.account(name))
    }

    AsyncFunction("pairingName") { (link: String) -> String in
      try pairingName(link: link)
    }

    AsyncFunction("send") { (connId: Int, epoch: Double, frames: [String]) in
      guard epoch >= 0, let active = self.activeTunnel(connId: connId) else { return }
      active.send(epoch: UInt64(epoch), frames: frames)
    }

    AsyncFunction("breakConnection") { (connId: Int, epoch: Double, reason: String) in
      guard epoch >= 0, let active = self.activeTunnel(connId: connId) else { return }
      active.breakConnection(epoch: UInt64(epoch), reason: reason)
    }

    AsyncFunction("becameActive") { (connId: Int) in
      self.activeTunnel(connId: connId)?.becameActive()
    }

    Function("hasOtaCodeSigning") { () -> Bool in
      guard let path = Bundle.main.path(forResource: "Expo", ofType: "plist"),
            let dict = NSDictionary(contentsOfFile: path),
            let cert = dict["EXUpdatesCodeSigningCertificate"] as? String else {
        return false
      }
      return !cert.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    Function("verifyEd25519") { (publicKey: String, message: String, signature: String) -> Bool in
      verifyEd25519(publicKey: publicKey, message: message, signature: signature)
    }
  }

  private func activeTunnel(connId: Int) -> Tunnel? {
    lock.lock()
    defer { lock.unlock() }
    return currentId == connId ? tunnel : nil
  }

  private func disconnectMatching(connId: Int?) {
    lock.lock()
    let old: Tunnel?
    if connId == nil || currentId == connId {
      old = tunnel
      tunnel = nil
      currentId = 0
    } else {
      old = nil
    }
    lock.unlock()
    old?.stop()
  }

  /// Swaps the tunnel, closing the previous one off the lock so its thread
  /// joins cleanly without blocking callbacks.
  private func replace(connId: Int?, next: Tunnel?) {
    lock.lock()
    let old = tunnel
    tunnel = next
    currentId = connId ?? 0
    lock.unlock()
    old?.stop()
  }

  fileprivate func emit(connId: Int, eventJson: String) {
    sendEvent("onEvent", ["connId": connId, "json": eventJson])
  }
}

private final class Forwarder: TunnelListener, @unchecked Sendable {
  private weak var module: HelyxFfiModule?
  private let connId: Int

  init(module: HelyxFfiModule, connId: Int) {
    self.module = module
    self.connId = connId
  }

  func onEvent(eventJson: String) throws {
    module?.emit(connId: connId, eventJson: eventJson)
  }
}

// MARK: - Keychain

enum Keychain {
  private static var service: String { (Bundle.main.bundleIdentifier ?? "dev.helyx.mobile") + ".pairing" }

  private static func item(_ account: String) -> [String: Any] {
    [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
  }

  static func load(account: String) -> Data? {
    var query = item(account)
    query[kSecReturnData as String] = true
    query[kSecMatchLimit as String] = kSecMatchLimitOne
    var found: CFTypeRef?
    guard SecItemCopyMatching(query as CFDictionary, &found) == errSecSuccess else { return nil }
    return found as? Data
  }

  static func save(_ data: Data, account: String) -> Bool {
    let key = item(account)
    let attributes: [String: Any] = [kSecValueData as String: data, kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
    let status = SecItemUpdate(key as CFDictionary, attributes as CFDictionary)
    guard status == errSecItemNotFound else { return status == errSecSuccess }
    var added = key
    added.merge(attributes) { _, new in new }
    return SecItemAdd(added as CFDictionary, nil) == errSecSuccess
  }

  static func delete(account: String) {
    SecItemDelete(item(account) as CFDictionary)
  }
}

final class KeychainPairing: PairingStorage, @unchecked Sendable {
  static func account(_ name: String) -> String { "pairing.\(name)" }

  static func state(_ name: String) -> Data? { Keychain.load(account: account(name)) }

  func save(state: Data) throws {
    struct Named: Decodable { let name: String }
    guard let name = try? JSONDecoder().decode(Named.self, from: state).name, Keychain.save(state, account: Self.account(name)) else {
      throw NetError.Invalid(reason: "the pairing was not saved in the Keychain")
    }
  }

  func load(name: String) throws -> Data? { Self.state(name) }
}

// MARK: - Minimal route decoding

enum Decode {
  struct Invalid: Error, CustomStringConvertible {
    let description: String
  }

  static func port(_ value: Int) throws -> UInt16 {
    guard (1...65_535).contains(value) else { throw Invalid(description: "the port is not 1 to 65535") }
    return UInt16(value)
  }

  static func routes(_ list: [[String: Any]]) throws -> [Route] {
    try list.map { route in
      guard let host = route["host"] as? String, let port = (route["port"] as? NSNumber)?.intValue else {
        throw Invalid(description: "a route needs a host and a port")
      }
      return Route(host: host, port: try Self.port(port))
    }
  }
}
