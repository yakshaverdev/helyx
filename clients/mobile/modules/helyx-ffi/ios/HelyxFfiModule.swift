import ExpoModulesCore
import Foundation
import Security

/// The Expo module over the UniFFI `Connection` of `clients/rust/ffi`: one
/// connection at a time, its operations as async functions, and each snapshot
/// as the `onSnapshot` event. The generated Swift bindings
/// (`Generated/helyx_client_ffi.swift`) compile into this pod, so their types
/// need no import. The state of each pairing lives in the iOS Keychain.
public final class HelyxFfiModule: Module {
  private var connection: Connection?
  private let lock = NSLock()

  public func definition() -> ModuleDefinition {
    Name("HelyxFfi")
    Events("onSnapshot")

    OnDestroy {
      self.replace(nil)
    }

    // Connect.

    AsyncFunction("connectLocal") { (address: String, port: Int, token: String, fallbacks: [[String: Any]]) in
      let listener = Forwarder(module: self)
      let routes = try Decode.routes(fallbacks)
      let next = routes.isEmpty
        ? try Connection(address: address, port: try Decode.port(port), token: token, listener: listener)
        : try Connection.newWithFallbacks(address: address, port: try Decode.port(port), token: token, fallbacks: routes, listener: listener)
      self.replace(next)
    }

    AsyncFunction("connectPair") { (link: String, _: [[String: Any]]) -> String in
      let name = try pairingName(link: link)
      let next = try Connection.pair(link: link, storage: KeychainPairing(), listener: Forwarder(module: self))
      self.replace(next)
      return name
    }

    AsyncFunction("connectPaired") { (name: String, fallbacks: [[String: Any]]) in
      guard let state = KeychainPairing.state(name) else {
        throw Exception(name: "NoPairing", description: "the pairing \(name) has no saved state; pair again")
      }
      let routes = try Decode.routes(fallbacks)
      let listener = Forwarder(module: self)
      let next = try Connection.pairedWithStorage(state: state, fallbacks: routes, storage: KeychainPairing(), listener: listener)
      self.replace(next)
    }

    AsyncFunction("disconnect") {
      self.replace(nil)
    }

    AsyncFunction("forgetPairing") { (name: String) in
      Keychain.delete(account: KeychainPairing.account(name))
    }

    AsyncFunction("pairingName") { (link: String) -> String in
      try pairingName(link: link)
    }

    // Commands with no send number.

    AsyncFunction("follow") { (session: String) in try self.current().follow(session: session) }
    AsyncFunction("liveSessions") { try self.current().liveSessions() }
    AsyncFunction("savedSessions") { (after: String?) in try self.current().savedSessions(after: after) }
    AsyncFunction("listWorktrees") { (cwd: String) in try self.current().listWorktrees(cwd: cwd) }
    AsyncFunction("becameActive") { try self.current().becameActive() }

    Function("hasOtaCodeSigning") { () -> Bool in
      guard let path = Bundle.main.path(forResource: "Expo", ofType: "plist"),
            let dict = NSDictionary(contentsOfFile: path),
            let cert = dict["EXUpdatesCodeSigningCertificate"] as? String else {
        return false
      }
      return !cert.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    // Operations: each gives the number of its send.

    AsyncFunction("startSession") { (cwd: String?) -> Double in Double(try self.current().startSession(cwd: cwd)) }
    AsyncFunction("startSessionWith") { (cwd: String?, model: String?, worktree: [String: Any]?, permission: String, effort: String?) -> Double in
      Double(try self.current().startSessionWith(cwd: cwd, model: model, worktree: try worktree.map(Decode.worktree), permission: try Decode.permission(permission), effort: effort))
    }
    AsyncFunction("resumeSession") { (id: String) -> Double in Double(try self.current().resumeSession(id: id)) }
    AsyncFunction("resumeFolder") { (cwd: String) -> Double in Double(try self.current().resumeFolder(cwd: cwd)) }
    AsyncFunction("prompt") { (session: String, text: String) -> Double in Double(try self.current().prompt(session: session, text: text)) }
    AsyncFunction("steer") { (session: String, text: String) -> Double in Double(try self.current().steer(session: session, text: text)) }
    AsyncFunction("followUp") { (session: String, text: String) -> Double in Double(try self.current().followUp(session: session, text: text)) }
    AsyncFunction("abort") { (session: String) -> Double in Double(try self.current().abort(session: session)) }
    AsyncFunction("stop") { (session: String) -> Double in Double(try self.current().stop(session: session)) }
    AsyncFunction("setModel") { (session: String, model: String) -> Double in Double(try self.current().setModel(session: session, model: model)) }
    AsyncFunction("setModelWithEffort") { (session: String, model: String, effort: String?) -> Double in
      Double(try self.current().setModelWithEffort(session: session, model: model, effort: effort))
    }
    AsyncFunction("setMode") { (session: String, permission: String?, interaction: String?) -> Double in
      Double(try self.current().setMode(session: session, permission: try permission.map(Decode.permission), interaction: try interaction.map(Decode.interaction)))
    }
    AsyncFunction("compact") { (session: String, text: String) -> Double in Double(try self.current().compact(session: session, text: text)) }
    AsyncFunction("answer") { (session: String, askId: String, answer: [String: Any]) -> Double in
      Double(try self.current().answer(session: session, askId: askId, answer: try Decode.answer(answer)))
    }
    AsyncFunction("organizeSession") { (session: String, action: [String: Any]) -> Double in
      Double(try self.current().organizeSession(session: session, action: try Decode.organize(action)))
    }
    AsyncFunction("listProviders") { () -> Double in Double(try self.current().listProviders()) }
    AsyncFunction("removeWorktree") { (path: String, force: Bool) -> Double in Double(try self.current().removeWorktree(path: path, force: force)) }
    AsyncFunction("gitDiff") { (cwd: String, scope: String, base: String?) -> Double in
      Double(try self.current().gitDiff(cwd: cwd, scope: try Decode.scope(scope), base: base))
    }
    AsyncFunction("gitCommit") { (cwd: String, message: String, paths: [String]?) -> Double in
      Double(try self.current().gitCommit(cwd: cwd, message: message, paths: paths))
    }
    AsyncFunction("gitPush") { (cwd: String) -> Double in Double(try self.current().gitPush(cwd: cwd)) }
    AsyncFunction("searchSessions") { (query: String, cwd: String?, limit: Int?) -> Double in
      Double(try self.current().searchSessions(query: query, cwd: cwd, limit: limit.map { UInt32(clamping: $0) }))
    }
    AsyncFunction("aside") { (session: String, text: String, model: String?) -> Double in
      Double(try self.current().aside(session: session, text: text, model: model))
    }
    AsyncFunction("handoff") { (session: String, goal: String?, model: String?) -> Double in
      Double(try self.current().handoff(session: session, goal: goal, model: model))
    }
    AsyncFunction("checkpointsList") { (session: String) -> Double in Double(try self.current().checkpointsList(session: session)) }
    AsyncFunction("checkpointsDiff") { (session: String, from: String, to: String?) -> Double in
      Double(try self.current().checkpointsDiff(session: session, from: from, to: to))
    }
    AsyncFunction("checkpointsRestore") { (session: String, turnId: String) -> Double in
      Double(try self.current().checkpointsRestore(session: session, turnId: turnId))
    }
    AsyncFunction("pushRegister") { (device: String, token: String, platform: String) -> Double in
      Double(try self.current().pushRegister(device: device, token: token, platform: platform))
    }

    AsyncFunction("pushUnregister") { (device: String) -> Double in
      Double(try self.current().pushUnregister(device: device))
    }
    AsyncFunction("mobileManifest") { (platform: String) -> Double in
      Double(try self.current().mobileManifest(platform: platform))
    }
    AsyncFunction("mobileHealth") { (version: String, status: String) -> Double in
      Double(try self.current().mobileHealth(version: version, status: status))
    }
    // An op with no method of its own, such as the op of a product extension:
    // its params are the JSON text of an object, and its result comes as the
    // `custom` reply of its send.
    AsyncFunction("invokeOp") { (op: String, paramsJson: String) -> Double in
      Double(try self.current().invokeOp(op: op, paramsJson: paramsJson))
    }
    AsyncFunction("voiceTranscribe") { (audioBase64: String, options: [String: Any]) -> Double in
      Double(try self.current().voiceTranscribe(audioBase64: audioBase64, options: Decode.transcribe(options)))
    }
  }

  /// The connection of the module; a call with none throws, and nothing goes on the wire.
  private func current() throws -> Connection {
    lock.lock()
    defer { lock.unlock() }
    guard let connection else { throw Exception(name: "NotConnected", description: "the connection is not open") }
    return connection
  }

  /// Swaps the connection. The old one stops at its release, which waits for
  /// its network thread, so the release runs off the lock.
  private func replace(_ next: Connection?) {
    lock.lock()
    let old = connection
    connection = next
    lock.unlock()
    _ = old
  }

  fileprivate func emit(_ snapshot: Snapshot) {
    guard let body = Encode.value(snapshot) as? [String: Any] else { return }
    sendEvent("onSnapshot", body)
  }
}

/// The listener of the network thread: it sends each snapshot to JS.
private final class Forwarder: NetListener, @unchecked Sendable {
  private weak var module: HelyxFfiModule?

  init(module: HelyxFfiModule) {
    self.module = module
  }

  func onSnapshot(snapshot: Snapshot) throws {
    module?.emit(snapshot)
  }
}

// MARK: - The Keychain

/// The secrets of the module in the Keychain: one generic-password item for
/// each pairing, readable after the first unlock and on this device only.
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

/// The states of the pairings, one Keychain item for each name. The bindings
/// save the state at the welcome of a pairing and load it to check that a new
/// link does not take the name of another server.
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

// MARK: - JS to Swift

/// The inputs of JS, as `src/lib/types.ts` writes them: a plain enum is its
/// lowerCamel case name, and an enum with fields is an object with `type`.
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

  static func worktree(_ value: [String: Any]) throws -> NewWorktree {
    guard let branch = value["branch"] as? String else { throw Invalid(description: "a new worktree needs a branch") }
    return NewWorktree(branch: branch, base: value["base"] as? String, startFromOrigin: (value["startFromOrigin"] as? Bool) ?? false)
  }

  static func permission(_ value: String) throws -> PermissionMode {
    switch value {
    case "supervised": return .supervised
    case "autoAcceptEdits": return .autoAcceptEdits
    case "auto": return .auto
    case "fullAccess": return .fullAccess
    default: throw Invalid(description: "unknown permission mode \(value)")
    }
  }

  static func interaction(_ value: String) throws -> InteractionMode {
    switch value {
    case "default": return .`default`
    case "plan": return .plan
    default: throw Invalid(description: "unknown interaction mode \(value)")
    }
  }

  static func scope(_ value: String) throws -> DiffScope {
    switch value {
    case "uncommitted": return .uncommitted
    case "branch": return .branch
    default: throw Invalid(description: "unknown diff scope \(value)")
    }
  }

  static func organize(_ value: [String: Any]) throws -> OrganizeAction {
    switch value["type"] as? String {
    case "pin": return .pin
    case "unpin": return .unpin
    case "snooze":
      guard let until = (value["until"] as? NSNumber)?.uint64Value else { throw Invalid(description: "a snooze needs a time") }
      return .snooze(until: until)
    case "unsnooze": return .unsnooze
    case "settle": return .settle
    case "reopen": return .reopen
    case "archive": return .archive
    case "markRead": return .markRead(seq: (value["seq"] as? NSNumber)?.uint64Value)
    default: throw Invalid(description: "unknown organize action")
    }
  }

  static func answer(_ value: [String: Any]) throws -> AskAnswer {
    switch value["type"] as? String {
    case "approval":
      return .approval(allow: (value["allow"] as? Bool) ?? false)
    case "form":
      let items = (value["items"] as? [[String: Any]]) ?? []
      return .form(items: items.map { FormAnswerItem(selected: ($0["selected"] as? [String]) ?? [], other: $0["other"] as? String) })
    case "secret":
      guard let secret = value["value"] as? String else { throw Invalid(description: "a secret needs a value") }
      return .secret(value: secret)
    case "cancel":
      return .cancel
    default:
      throw Invalid(description: "unknown answer")
    }
  }

  static func transcribe(_ value: [String: Any]) -> Transcribe {
    Transcribe(mime: value["mime"] as? String, language: value["language"] as? String, draft: value["draft"] as? String, cleanupModel: value["cleanupModel"] as? String)
  }
}

// MARK: - Swift to JS

/// Encodes a UniFFI value for the bridge by reflection: a record is an object
/// of its fields, a plain enum is its case name, an enum with fields is an
/// object with `type` and its fields, an optional is its value or null.
enum Encode {
  /// The field name of each case with one field: Swift reflects a single
  /// associated value without its label.
  private static let singleField: [String: String] = [
    "gitCommit": "sha", "gitPush": "output", "aside": "text", "sessionsSearch": "hits", "transcript": "text",
    "checkpointsRestore": "turnId", "failed": "reason", "error": "text",
    "message": "message", "orphan": "message", "text": "text", "thinking": "text", "unknown": "kind",
    "snooze": "until", "markRead": "seq", "approval": "allow", "form": "items", "secret": "value",
  ]

  /// The enums that have a case with fields and a case without: each case crosses as an object.
  private static let enumsWithFields: Set<String> = ["TurnOutcome", "SendOutcome", "RequestState", "NetError", "AskAnswer", "OrganizeAction"]

  static func value(_ any: Any) -> Any {
    switch any {
    case let s as String: return s
    case let b as Bool: return b
    case let n as UInt64: return Double(n)
    case let n as UInt32: return Double(n)
    case let n as UInt16: return Double(n)
    case let n as Int: return n
    case let n as Double: return n
    case let d as Data: return d.base64EncodedString()
    default: break
    }
    let mirror = Mirror(reflecting: any)
    switch mirror.displayStyle {
    case .optional:
      guard let child = mirror.children.first else { return NSNull() }
      return value(child.value)
    case .collection, .set:
      return mirror.children.map { value($0.value) }
    case .struct, .class:
      return fields(mirror)
    case .enum:
      guard let child = mirror.children.first, let name = child.label else {
        // A case with no fields: a name in a plain enum, an object in an enum with fields.
        let name = String(describing: any)
        return enumsWithFields.contains(String(describing: type(of: any))) ? ["type": name] : name
      }
      var out: [String: Any] = ["type": name]
      let payload = Mirror(reflecting: child.value)
      if payload.displayStyle == .tuple, payload.children.allSatisfy({ $0.label.map { !$0.hasPrefix(".") } ?? false }) {
        for field in payload.children { out[field.label!] = value(field.value) }
      } else {
        out[singleField[name] ?? "value"] = value(child.value)
      }
      return out
    default:
      return String(describing: any)
    }
  }

  private static func fields(_ mirror: Mirror) -> [String: Any] {
    var out: [String: Any] = [:]
    for child in mirror.children {
      if let label = child.label { out[label] = value(child.value) }
    }
    return out
  }
}
