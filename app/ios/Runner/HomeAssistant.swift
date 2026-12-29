import Foundation
import Network
import Security

typealias JSON = [String: Any]

struct DoorbellCompanionError: LocalizedError {
  var errorDescription: String?
  init(_ message: String) { errorDescription = message }
}

struct HAAuthRejectedError: LocalizedError {
  var errorDescription: String? { "Home Assistant rejected the session" }
}

struct HARefreshRejectedError: LocalizedError {
  var errorDescription: String? { "Sign in to Home Assistant again" }
}

struct HARefreshFailedError: LocalizedError {
  let retryable: Bool
  var errorDescription: String? { "Could not refresh Home Assistant sign-in" }
}

struct HAWebSocketUnavailableError: LocalizedError {
  var errorDescription: String? { "Home Assistant WebSocket is unreachable" }
}

func isHomeAssistantTransportError(_ failure: Error) -> Bool {
  let error = failure as NSError
  if error.domain == NSPOSIXErrorDomain {
    return [ECONNABORTED, ECONNRESET, ENOTCONN, EPIPE, ETIMEDOUT, ENETDOWN, ENETUNREACH, EHOSTUNREACH]
      .contains(Int32(error.code))
  }
  guard error.domain == NSURLErrorDomain else { return false }
  return [URLError.timedOut, .cannotFindHost, .cannotConnectToHost, .networkConnectionLost,
          .dnsLookupFailed, .notConnectedToInternet, .resourceUnavailable, .dataNotAllowed]
    .contains(URLError.Code(rawValue: error.code))
}

struct HAHTTPError: LocalizedError {
  let status: Int
  let path: String
  var errorDescription: String? { "Home Assistant returned HTTP \(status) for \(path)" }
}

/// A Home Assistant entity that can be triggered with one tap from the call screen.
struct HAAction: Codable {
  static let domains: Set<String> = ["lock", "cover", "light", "switch", "button", "input_button", "script", "automation"]

  let entityId: String
  let name: String
  /// Whether a lock supports the `lock.open` service (LockEntityFeature.OPEN).
  let supportsOpen: Bool
  var homeIcon: String?

  private static let glyphs: [String: String] = {
    guard let url = Bundle.main.privateFrameworksURL?
      .appendingPathComponent("App.framework/flutter_assets/assets/fonts/mdi.json"),
          let data = try? Data(contentsOf: url) else { return [:] }
    return (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
  }()

  var mdiGlyph: String? { homeIcon.flatMap { Self.glyphs[$0] } }

  var domain: String { String(entityId.split(separator: ".").first ?? "") }
  var flutterValue: JSON {
    var value: JSON = ["entityId": entityId, "name": name, "domain": domain]
    value["mdiGlyph"] = mdiGlyph
    return value
  }

  /// The Home Assistant service that triggers this entity with a single tap.
  var service: (domain: String, name: String) {
    switch domain {
    case "lock": ("lock", supportsOpen ? "open" : "unlock")
    case "cover": ("cover", "open_cover")
    case "light", "switch", "automation": (domain, "toggle")
    case "button", "input_button": (domain, "press")
    default: ("script", "turn_on")
    }
  }

  func serviceData(for bell: Doorbell) -> JSON {
    var data: JSON = ["entity_id": entityId]
    if domain == "script" {
      data["variables"] = ["camera_entity_id": bell.camera, "doorbell_name": bell.name]
    }
    return data
  }

  static func discover(states: [JSON]) -> [HAAction] {
    states.compactMap { state in
      guard let id = state["entity_id"] as? String,
            domains.contains(String(id.split(separator: ".").first ?? "")) else { return nil }
      let attributes = state["attributes"] as? JSON
      let features = attributes?["supported_features"] as? Int ?? 0
      return HAAction(entityId: id, name: attributes?["friendly_name"] as? String ?? id,
                      supportsOpen: features & 1 != 0, homeIcon: attributes?["icon"] as? String)
    }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
  }
}

struct Doorbell: Codable {
  let camera: String
  let name: String
  let triggers: [String]
  var nativeRingEvents: [String]?
  var talkback = false
  var enabled = true
  /// Data channel label Home Assistant asks for in the WebRTC offer (Nest WebRTC cameras need one).
  var dataChannel: String?
  /// Entities shown as buttons on the call screen for this doorbell.
  var actions: [String]?

  var flutterValue: JSON {
    ["cameraEntityId": camera, "name": name, "enabled": enabled, "actionEntityIds": actions ?? []]
  }

  func automationTrigger(for entity: String, id: String) -> JSON {
    if nativeRingEvents?.contains(entity) == true {
      return ["trigger": "event.received", "id": id,
              "target": ["entity_id": entity], "options": ["event_type": ["ring"]]]
    }
    var trigger: JSON = ["trigger": "state", "entity_id": entity, "id": id]
    if entity.hasPrefix("binary_sensor.") {
      trigger["to"] = "on"
    } else {
      trigger["not_from"] = ["unknown", "unavailable"]
      trigger["not_to"] = ["unknown", "unavailable"]
    }
    return trigger
  }
}

struct HACredentials: Codable {
  let url: URL
  let clientID: String
  let refreshToken: String
  var accessToken: String
  var expiration: Date
  var pendingRevocation: URL?
}

@MainActor
final class HomeAssistant {
  static let callback = "doorbell-companion://auth-callback"
  static let relayURL = URL(string: Bundle.main.object(forInfoDictionaryKey: "DoorbellCompanionRelayURL") as? String ?? "")!
  static var clientID: String { relayURL.appendingPathComponent("ios").absoluteString }

  private let defaults: UserDefaults
  private let session: URLSession
  private let loadStoredCredentials: () -> HACredentials?
  private let saveStoredCredentials: (HACredentials) throws -> Void
  private let deleteStoredCredentials: () throws -> Void
  private let webSockets = URLSession(configuration: .ephemeral)
  private var refreshTask: Task<String, Error>?
  private var credentials: HACredentials?
  private(set) var doorbells: [Doorbell]
  private(set) var availableActions: [HAAction]
  /// Entities shown on the call screen of every doorbell.
  private(set) var globalActions: [String]
  /// Icon keys the user picked per action entity; missing entries use the default for the entity type.
  private(set) var actionIcons: [String: String]
  private(set) var localURL: URL?
  private(set) var externalURL: URL?
  private var instanceID: String?
  private var instanceIDFetchedAt: TimeInterval = 0
  private let localVerifier = LocalHomeAssistant()
  private var deviceRegistration: String?
  private var registeredPushToken: String?
  private var registrationServer: URL?
  private let deviceID: String

  var url: URL? { credentials?.url }
  var pendingDisconnect: Bool { credentials?.pendingRevocation != nil }
  var endpoints: [URL] {
    var urls = [localURL, externalURL, url].compactMap { $0 }
    var seen = Set<String>()
    urls.removeAll { !seen.insert($0.absoluteString.lowercased()).inserted }
    return urls
  }
  var name: String { "Doorbell Companion iOS \(deviceID)" }
  private var notifyService: String { "mobile_app_doorbell_companion_ios_\(deviceID)" }

  init(
    defaults: UserDefaults = .standard,
    session: URLSession? = nil,
    loadStoredCredentials: @escaping () -> HACredentials? = HomeAssistant.loadCredentials,
    saveStoredCredentials: @escaping (HACredentials) throws -> Void = HomeAssistant.saveCredentials,
    deleteStoredCredentials: @escaping () throws -> Void = HomeAssistant.deleteCredentials
  ) {
    self.defaults = defaults
    self.session = session ?? {
      let configuration = URLSessionConfiguration.ephemeral
      configuration.timeoutIntervalForRequest = 8
      configuration.timeoutIntervalForResource = 15
      return URLSession(configuration: configuration)
    }()
    self.loadStoredCredentials = loadStoredCredentials
    self.saveStoredCredentials = saveStoredCredentials
    self.deleteStoredCredentials = deleteStoredCredentials
    // Keychain items survive app uninstall on iOS, while UserDefaults is wiped.
    // Record device_id only after Keychain cleanup succeeds so a failed deletion retries on next launch.
    if let existingDeviceID = defaults.string(forKey: "device_id") {
      deviceID = existingDeviceID
      credentials = loadStoredCredentials()
    } else {
      credentials = nil
      deviceID = String(
        UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12)
      ).lowercased()
      if (try? deleteStoredCredentials()) != nil {
        defaults.set(deviceID, forKey: "device_id")
      }
    }
    doorbells = defaults.data(forKey: "doorbells").flatMap {
      try? JSONDecoder().decode([Doorbell].self, from: $0)
    } ?? []
    availableActions = defaults.data(forKey: "available_actions").flatMap {
      try? JSONDecoder().decode([HAAction].self, from: $0)
    } ?? []
    globalActions = defaults.stringArray(forKey: "global_actions") ?? []
    actionIcons = defaults.dictionary(forKey: "action_icons") as? [String: String] ?? [:]
    localURL = defaults.url(forKey: "local_url")
    externalURL = defaults.url(forKey: "external_url")
    instanceID = defaults.string(forKey: "instance_id")
    deviceRegistration = defaults.string(forKey: "registration")
    registeredPushToken = defaults.string(forKey: "registered_push_token")
    registrationServer = defaults.url(forKey: "registration_server")
    localVerifier.watch { [weak self] in self?.unverifiedLocalTargets() ?? [] }
  }

  nonisolated static func serverURL(_ raw: String) throws -> URL {
    let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    var components = URLComponents(string: value.contains("://") ? value : "https://\(value)")
    guard let scheme = components?.scheme?.lowercased(), ["http", "https"].contains(scheme),
          let host = components?.host, !host.isEmpty,
          components?.user == nil, components?.password == nil,
          components?.query == nil, components?.fragment == nil else {
      throw DoorbellCompanionError("Enter a valid Home Assistant URL")
    }
    while components?.path.hasSuffix("/") == true { components?.path.removeLast() }
    guard let url = components?.url else { throw DoorbellCompanionError("Invalid Home Assistant URL") }
    return url
  }

  func saveLocalURL(_ candidate: URL?) {
    guard let candidate, candidate.absoluteString.lowercased() != url?.absoluteString.lowercased() else { return }
    localURL = candidate
    defaults.set(candidate, forKey: "local_url")
    localVerifier.precheck()
  }

  func cachedICEServers() -> [JSON]? {
    guard let data = defaults.data(forKey: "ice_servers"),
          let servers = (try? JSONSerialization.jsonObject(with: data)) as? [JSON],
          !servers.isEmpty else { return nil }
    let raw = String(decoding: data, as: UTF8.self)
    let hasTurn = raw.contains("\"credential\"") || raw.contains("turn:") || raw.contains("turns:")
    if hasTurn {
      let savedAt = defaults.double(forKey: "ice_servers_time")
      if Date().timeIntervalSince1970 - savedAt >= 6 * 60 * 60 { return nil }
    }
    return servers
  }

  func saveTalkback(_ supported: Bool, camera: String) {
    guard let index = doorbells.firstIndex(where: { $0.camera == camera }),
          doorbells[index].talkback != supported else { return }
    doorbells[index].talkback = supported
    saveDoorbells()
  }

  /// Remembers a camera's data channel from a call's client config so the next prebuilt offer includes it.
  func saveDataChannel(_ label: String?, camera: String) {
    var changed = false
    for index in doorbells.indices where doorbells[index].camera == camera && doorbells[index].dataChannel != label {
      doorbells[index].dataChannel = label
      changed = true
    }
    if changed { saveDoorbells() }
  }

  func saveICEServers(_ servers: [JSON]) {
    guard !servers.isEmpty,
          let data = try? JSONSerialization.data(withJSONObject: servers) else { return }
    defaults.set(data, forKey: "ice_servers")
    defaults.set(Date().timeIntervalSince1970, forKey: "ice_servers_time")
  }

  func signIn(at url: URL, with code: String, verifier: String) async throws {
    let response = try await tokenResponse(url: url, fields: [
      "grant_type": "authorization_code", "code": code, "client_id": Self.clientID,
      "code_verifier": verifier,
    ])
    guard let access = response["access_token"] as? String,
          let refresh = response["refresh_token"] as? String else {
      throw DoorbellCompanionError("Home Assistant did not return sign-in credentials")
    }
    let value = HACredentials(
      url: url, clientID: Self.clientID, refreshToken: refresh, accessToken: access,
      expiration: Date().addingTimeInterval(response["expires_in"] as? Double ?? 1800)
    )
    try saveStoredCredentials(value)
    defaults.set(deviceID, forKey: "device_id")
    if credentials?.url != url {
      localURL = nil
      externalURL = nil
      instanceID = nil
      localVerifier.clear()
      defaults.removeObject(forKey: "local_url")
      defaults.removeObject(forKey: "external_url")
      defaults.removeObject(forKey: "instance_id")
      defaults.removeObject(forKey: "ice_servers")
      defaults.removeObject(forKey: "ice_servers_time")
    }
    credentials = value
    if registrationServer != url {
      deviceRegistration = nil
      registeredPushToken = nil
      defaults.removeObject(forKey: "registration")
      defaults.removeObject(forKey: "registered_push_token")
      defaults.removeObject(forKey: "synced_doorbell_subscription")
    }
  }

  func accessToken(forceRefresh: Bool = false) async throws -> String {
    if let refreshTask { return try await refreshTask.value }
    guard let credentials else { throw DoorbellCompanionError("Sign in to Home Assistant first") }
    if !forceRefresh && credentials.expiration.timeIntervalSinceNow > 120 {
      return credentials.accessToken
    }
    let candidates = endpoints
    let fields = [
      "grant_type": "refresh_token", "refresh_token": credentials.refreshToken,
      "client_id": credentials.clientID,
    ]
    let task = Task {
      let refreshed = try await withThrowingTaskGroup(of: Result<HACredentials, Error>.self) { group in
        for endpoint in candidates {
          group.addTask { @MainActor in
            do {
              let response = try await self.tokenResponse(url: endpoint, fields: fields)
              guard let access = response["access_token"] as? String, !access.isEmpty else {
                throw DoorbellCompanionError("Home Assistant did not return an access token")
              }
              var updated = credentials
              updated.accessToken = access
              updated.expiration = Date().addingTimeInterval(response["expires_in"] as? Double ?? 1800)
              return .success(updated)
            } catch {
              return .failure(error)
            }
          }
        }
        var rejected = false
        var onlyTransportFailures = !candidates.isEmpty
        for try await result in group {
          switch result {
          case .success(let updated):
            group.cancelAll()
            return updated
          case .failure(let error):
            if error is HARefreshRejectedError { rejected = true }
            if !isHomeAssistantTransportError(error) { onlyTransportFailures = false }
          }
        }
        try Task.checkCancellation()
        if rejected { throw HARefreshRejectedError() }
        throw HARefreshFailedError(retryable: onlyTransportFailures)
      }
      try Task.checkCancellation()
      guard self.credentials?.refreshToken == credentials.refreshToken else { throw CancellationError() }
      try saveStoredCredentials(refreshed)
      self.credentials = refreshed
      return refreshed.accessToken
    }
    refreshTask = task
    defer { refreshTask = nil }
    return try await task.value
  }

  func authorizedSocket(at endpoint: URL, token: String, session: URLSession? = nil) async throws -> HASocket {
    try await authorizedSocket(at: endpoint, session: session) { token }
  }

  func authorizedSocket(at endpoint: URL, session: URLSession? = nil, token: () async throws -> String) async throws -> HASocket {
    guard await verifyLocalEndpoint(endpoint) else { throw URLError(.cannotConnectToHost) }
    let socket = HASocket(baseURL: endpoint, session: session ?? webSockets)
    do {
      guard try await socket.receive()["type"] as? String == "auth_required" else {
        throw DoorbellCompanionError("Unexpected Home Assistant WebSocket response")
      }
      let access = try await token()
      try Task.checkCancellation()
      try await socket.send(["type": "auth", "access_token": access])
      let responseType = try await socket.receive()["type"] as? String
      if responseType == "auth_invalid" {
        throw HAAuthRejectedError()
      }
      guard responseType == "auth_ok" else {
        throw DoorbellCompanionError("Home Assistant rejected the camera session")
      }
      return socket
    } catch {
      socket.close()
      throw error
    }
  }

  /// Races all known endpoints in parallel and retries once with a force-refreshed token if HA rejects auth.
  func firstAuthorizedSocket(endpoints: [URL], tokenTask: Task<String, Error>? = nil) async throws -> HASocket {
    do {
      let resolvedTokenTask = tokenTask ?? Task { [self] in try await self.accessToken() }
      return try await raceAuthorizedSockets(endpoints: endpoints, tokenTask: resolvedTokenTask)
    } catch is HAAuthRejectedError {
      let refreshed = try await accessToken(forceRefresh: true)
      let retryTask = Task<String, Error> { refreshed }
      return try await raceAuthorizedSockets(endpoints: endpoints, tokenTask: retryTask)
    }
  }

  private func raceAuthorizedSockets(endpoints: [URL], tokenTask: Task<String, Error>) async throws -> HASocket {
    enum Attempt {
      case connected(HASocket)
      case authRejected
      case refreshRejected
      case refreshFailed(HARefreshFailedError)
      case failed
      case timeout
    }
    let outcome: Attempt = await withTaskGroup(of: Attempt.self) { group in
      for endpoint in endpoints {
        group.addTask { @MainActor [self] in
          do {
            let socket = try await self.authorizedSocket(at: endpoint) { try await tokenTask.value }
            if Task.isCancelled {
              socket.close()
              return .failed
            }
            return .connected(socket)
          } catch is HAAuthRejectedError {
            return .authRejected
          } catch is HARefreshRejectedError {
            return .refreshRejected
          } catch let error as HARefreshFailedError {
            return .refreshFailed(error)
          } catch {
            return .failed
          }
        }
      }
      group.addTask {
        // The socket exchange gets its own deadline after the shared refresh finishes.
        do {
          _ = try await tokenTask.value
        } catch is HARefreshRejectedError {
          return .refreshRejected
        } catch let error as HARefreshFailedError {
          return .refreshFailed(error)
        } catch {
          return .timeout
        }
        try? await Task.sleep(nanoseconds: 8_000_000_000)
        return .timeout
      }
      var pending = endpoints.count
      var failure = Attempt.failed
      while let result = await group.next() {
        switch result {
        case .connected(let socket):
          group.cancelAll()
          for await other in group {
            if case .connected(let loser) = other { loser.close() }
          }
          return .connected(socket)
        case .authRejected:
          failure = .authRejected
          pending -= 1
          if pending > 0 { continue }
        case .refreshRejected, .refreshFailed:
          // Every endpoint awaits the same token task.
          failure = result
        case .failed:
          pending -= 1
          if pending > 0 { continue }
        case .timeout:
          break
        }
        group.cancelAll()
        for await other in group {
          switch other {
          case .connected(let loser): loser.close()
          case .refreshRejected, .refreshFailed: failure = other
          case .authRejected:
            if case .failed = failure { failure = other }
          case .failed, .timeout: break
          }
        }
        return failure
      }
      return failure
    }
    if Task.isCancelled {
      if case .connected(let socket) = outcome { socket.close() }
      throw CancellationError()
    }
    switch outcome {
    case .connected(let socket):
      return socket
    case .authRejected:
      throw HAAuthRejectedError()
    case .refreshRejected:
      throw HARefreshRejectedError()
    case .refreshFailed(let error):
      throw error
    case .failed, .timeout:
      throw HAWebSocketUnavailableError()
    }
  }

  func refreshDoorbells() async throws {
    let socket = try await firstAuthorizedSocket(endpoints: endpoints)
    defer { socket.close() }

    // Phase 1: fetch registries, states, and config in a single pipelined RTT.
    let phase1 = try await socket.pipeline([
      (type: "config/device_registry/list", fields: [:], required: true),
      (type: "config/entity_registry/list", fields: [:], required: true),
      (type: "get_states", fields: [:], required: true),
      (type: "get_config", fields: [:], required: true),
    ])
    let devices = phase1[0] as? [JSON] ?? []
    let entities = phase1[1] as? [JSON] ?? []
    let states = phase1[2] as? [JSON] ?? []
    let config = phase1[3] as? JSON ?? [:]

    let disabled = Set(doorbells.filter { !$0.enabled }.map(\.camera))
    var discovered = Self.discoverDoorbells(devices: devices, entities: entities, states: states,
                                            version: config["version"] as? String)

    // Phase 2: disable preload_stream (faster IDR keyframe on Protect), warm ICE config, and read capabilities.
    if !discovered.isEmpty {
      var phase2Requests: [(type: String, fields: JSON, required: Bool)] = []
      for bell in discovered {
        phase2Requests.append((
          type: "camera/update_prefs",
          fields: ["entity_id": bell.camera, "preload_stream": false],
          required: false
        ))
      }
      let capStartIndex = phase2Requests.count
      for bell in discovered {
        phase2Requests.append((
          type: "camera/capabilities",
          fields: ["entity_id": bell.camera],
          required: false
        ))
      }
      let configStartIndex = phase2Requests.count
      for bell in discovered {
        phase2Requests.append((
          type: "camera/webrtc/get_client_config",
          fields: ["entity_id": bell.camera],
          required: false
        ))
      }

      let phase2 = try await socket.pipeline(phase2Requests)
      var savedICE = false
      for index in discovered.indices {
        let cap = phase2[capStartIndex + index] as? JSON
        discovered[index].talkback = cap?["two_way_audio"] as? Bool
          ?? selectedDoorbell(camera: discovered[index].camera)?.talkback ?? false
        let clientConfig = phase2[configStartIndex + index] as? JSON
        if !savedICE,
           let servers = (clientConfig?["configuration"] as? JSON)?["iceServers"] as? [JSON] {
          saveICEServers(servers)
          savedICE = true
        }
        discovered[index].dataChannel = clientConfig?["dataChannel"] as? String
        discovered[index].enabled = !disabled.contains(discovered[index].camera)
      }
    }

    // Read the selections now, not before the awaits above: an edit saved while the refresh was
    // running must not be undone by it.
    let chosenActions = Dictionary(doorbells.compactMap { bell in bell.actions.map { (bell.camera, $0) } },
                                   uniquingKeysWith: { first, _ in first })
    for index in discovered.indices {
      discovered[index].actions = chosenActions[discovered[index].camera]
    }
    doorbells = discovered
    availableActions = HAAction.discover(states: states)
    defaults.set(try? JSONEncoder().encode(availableActions), forKey: "available_actions")
    saveDoorbells()
    if let advertisedInternal = (config["internal_url"] as? String).flatMap({ try? Self.serverURL($0) }) {
      let existingIsIP = localURL?.host.map { !$0.lowercased().hasSuffix(".local") } == true
      let advertisedIsLocal = advertisedInternal.host?.lowercased().hasSuffix(".local") == true
      if !(existingIsIP && advertisedIsLocal) {
        localURL = advertisedInternal
      }
    }
    externalURL = (config["external_url"] as? String).flatMap { try? Self.serverURL($0) }
    defaults.set(localURL, forKey: "local_url")
    defaults.set(externalURL, forKey: "external_url")
    localVerifier.precheck()
  }

  static func discoverDoorbells(devices: [JSON], entities: [JSON], states: [JSON],
                                version: String? = nil) -> [Doorbell] {
    var names: [String: String] = [:]
    for device in devices {
      guard let id = device["id"] as? String else { continue }
      names[id] = device["name_by_user"] as? String ?? device["name"] as? String
    }
    var friendlyNames: [String: String] = [:]
    var doorbellStates = Set<String>()
    var ringEvents = Set<String>()
    for state in states {
      guard let id = state["entity_id"] as? String else { continue }
      let attributes = state["attributes"] as? JSON
      friendlyNames[id] = attributes?["friendly_name"] as? String
      if attributes?["device_class"] as? String == "doorbell" {
        doorbellStates.insert(id)
      }
      if (attributes?["event_types"] as? [String])?.contains("ring") == true {
        ringEvents.insert(id)
      }
    }
    // The event.received trigger became available without opting in to Labs in 2026.7.
    let versionParts = version?.split(separator: ".") ?? []
    let supportsEventTrigger = versionParts.count >= 2 &&
      (Int(versionParts[0]) ?? 0, Int(versionParts[1]) ?? 0) >= (2026, 7)
    var cameras: [String: [JSON]] = [:]
    var standalone: [JSON] = []
    var rings: [String: [String]] = [:]
    for entity in entities {
      guard entity["disabled_by"] == nil || entity["disabled_by"] is NSNull,
            let id = entity["entity_id"] as? String else { continue }
      let device = entity["device_id"] as? String
      if id.hasPrefix("camera.") {
        if let device { cameras[device, default: []].append(entity) }
        else { standalone.append(entity) }
      } else if let device, id.hasPrefix("binary_sensor.") || id.hasPrefix("event.") {
        let classes = ["translation_key", "original_device_class", "device_class"]
        // Reolink only creates its Visitor sensor for doorbell channels, and it has no device class.
        let reolinkVisitor = id.hasPrefix("binary_sensor.") && entity["platform"] as? String == "reolink"
          && entity["translation_key"] as? String == "visitor"
        if doorbellStates.contains(id) || reolinkVisitor
            || classes.contains(where: { entity[$0] as? String == "doorbell" })
            || id.hasSuffix("_doorbell") {
          rings[device, default: []].append(id)
          if id.hasPrefix("event."), entity["platform"] as? String == "unifiprotect" {
            ringEvents.insert(id)
          }
        }
      }
    }
    var result: [Doorbell] = []
    for (device, triggers) in rings {
      guard let best = cameras[device]?.min(by: { cameraRank($0) < cameraRank($1) }),
            let camera = best["entity_id"] as? String else { continue }
      let events = triggers.filter { $0.hasPrefix("event.") }
      let selected = events.isEmpty ? triggers : events
      let native = supportsEventTrigger ? events.filter { ringEvents.contains($0) } : []
      result.append(Doorbell(camera: camera, name: names[device] ?? friendlyNames[camera] ?? camera,
                             triggers: selected, nativeRingEvents: native.isEmpty ? nil : native))
    }
    if result.isEmpty {
      result = (cameras.values.flatMap { $0 } + standalone).compactMap { entity in
        guard let camera = entity["entity_id"] as? String else { return nil }
        let device = entity["device_id"] as? String
        let name = device.flatMap { names[$0] } ?? friendlyNames[camera] ?? camera
        return Doorbell(camera: camera, name: name, triggers: [])
      }
    }
    return result.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
  }

  private static func cameraRank(_ entity: JSON) -> Int {
    let id = entity["entity_id"] as? String ?? ""
    let unique = entity["unique_id"] as? String ?? ""
    if unique.hasSuffix("_1") || id.contains("medium") { return 0 }
    if unique.hasSuffix("_0") { return 1 }
    if id.contains("package") || unique.hasSuffix("_3") { return 3 }
    return 2
  }

  func selectedDoorbell(camera: String? = nil) -> Doorbell? {
    if let camera, !camera.isEmpty { return doorbells.first { $0.camera == camera } }
    return doorbells.first { $0.enabled }
  }

  func setEnabled(_ camera: String, _ enabled: Bool) {
    if let index = doorbells.firstIndex(where: { $0.camera == camera }) {
      doorbells[index].enabled = enabled
      saveDoorbells()
    }
  }

  /// Sets the call-screen actions for one doorbell, or for all doorbells when `camera` is nil.
  func setActions(camera: String?, _ ids: [String]) {
    guard let camera, !camera.isEmpty else {
      globalActions = ids
      defaults.set(ids, forKey: "global_actions")
      return
    }
    if let index = doorbells.firstIndex(where: { $0.camera == camera }) {
      doorbells[index].actions = ids.isEmpty ? nil : ids
      saveDoorbells()
    }
  }

  func setActionIcon(_ entity: String, _ icon: String?) {
    if let icon, !icon.isEmpty { actionIcons[entity] = icon } else { actionIcons[entity] = nil }
    defaults.set(actionIcons, forKey: "action_icons")
  }

  /// Actions for a call: the ones for every doorbell first, then this doorbell's own.
  func actions(for camera: String) -> [HAAction] {
    let own = doorbells.first { $0.camera == camera }?.actions ?? []
    var seen = Set<String>()
    return (globalActions + own).filter { seen.insert($0).inserted }.compactMap { id in
      availableActions.first { $0.entityId == id }
    }
  }

  func runAction(_ action: HAAction, for bell: Doorbell) async throws {
    let token = try await accessToken()
    let candidates = endpoints
    let endpoint = candidates.count == 1 ? candidates[0] : try await reachableEndpoint(token: token)
    let service = action.service
    _ = try await request(at: endpoint, path: "api/services/\(service.domain)/\(service.name)",
                          token: token, json: action.serviceData(for: bell))
  }

  func setupPush(token pushToken: String, force: Bool = false) async throws {
    guard url != nil else { return }
    let syncKey = "synced_doorbell_subscription"
    let enabled = doorbells.filter { $0.enabled && !$0.triggers.isEmpty }
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    let subscriptionState = try Data("shared-calls-v2:".utf8) + encoder.encode(enabled)
    if !force, deviceRegistration != nil, registeredPushToken == pushToken, instanceID != nil,
       defaults.data(forKey: syncKey) == subscriptionState {
      return
    }
    let token = try await accessToken()
    let endpoint = try await reachableEndpoint(token: token)
    let pushURL = Self.relayURL.appendingPathComponent("push/ios").absoluteString
    let appData = ["push_url": pushURL, "push_token": pushToken]
    let deviceInfo: JSON = [
      "device_name": name, "manufacturer": "Apple", "model": "iOS",
      "app_version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") ?? "1.0",
      "os_version": ProcessInfo.processInfo.operatingSystemVersionString, "app_data": appData,
    ]
    if let registration = deviceRegistration, registeredPushToken != pushToken || force {
      do {
        _ = try await request(at: endpoint, path: "api/webhook/\(registration)", json: [
          "type": "update_registration", "data": deviceInfo,
        ])
      } catch let error as HAHTTPError where error.status == 404 || error.status == 410 {
        deviceRegistration = nil
      }
    }
    if deviceRegistration == nil {
      let appID = Bundle.main.bundleIdentifier ?? "nl.niek.doorbellcompanion"
      let response = try await request(at: endpoint, path: "api/mobile_app/registrations",
                                       token: token, json: deviceInfo.merging([
        "device_id": deviceID, "app_id": appID, "app_name": "Doorbell Companion",
        "os_name": "iOS", "supports_encryption": false,
      ]) { _, new in new })
      guard let object = try JSONSerialization.jsonObject(with: response) as? JSON,
            let webhook = object["webhook_id"] as? String else {
        throw DoorbellCompanionError("Home Assistant did not register this iPhone")
      }
      deviceRegistration = webhook
      registrationServer = url
      defaults.set(webhook, forKey: "registration")
      defaults.set(url, forKey: "registration_server")
    }
    registeredPushToken = pushToken
    defaults.set(pushToken, forKey: "registered_push_token")
    if force || instanceID == nil, let registration = deviceRegistration {
      await saveInstanceID(at: endpoint, registration: registration)
    }

    try await syncSharedAutomation(at: endpoint, token: token, refreshTriggers: force)
    guard let registration = deviceRegistration else { throw DoorbellCompanionError("Missing phone registration") }
    var routes: [String: [String: String]] = [:]
    for bell in enabled {
      for entity in bell.triggers {
        routes[entity] = ["camera_entity_id": bell.camera, "doorbell_name": bell.name]
      }
    }
    let subscription: JSON = ["service": "notify.\(notifyService)", "doorbells": routes]
    let result = try await request(at: endpoint, path: "api/webhook/\(registration)", json: [
      "type": "register_sensor", "data": [
        "type": "sensor", "unique_id": "doorbell_companion_subscription", "name": "Doorbell subscription",
        "entity_category": "diagnostic", "state": routes.count,
        "attributes": ["doorbell_companion_subscription": subscription],
      ],
    ])
    guard (try JSONSerialization.jsonObject(with: result) as? JSON)?["success"] as? Bool == true else {
      throw DoorbellCompanionError("Home Assistant could not save this phone's doorbell subscriptions")
    }
    defaults.set(subscriptionState, forKey: syncKey)
  }

  static func sharedAutomationTemplate() throws -> JSON {
    guard let assetURL = Bundle.main.privateFrameworksURL?
      .appendingPathComponent("App.framework/flutter_assets/assets/doorbell_automation.json"),
          let config = try JSONSerialization.jsonObject(with: Data(contentsOf: assetURL)) as? JSON else {
      throw DoorbellCompanionError("Doorbell automation template is missing")
    }
    return config
  }

  private func syncSharedAutomation(at endpoint: URL, token: String, refreshTriggers: Bool) async throws {
    var config = try Self.sharedAutomationTemplate()
    guard let id = config["id"] as? String, let dispatchTriggers = config["triggers"] as? [JSON] else {
      throw DoorbellCompanionError("Invalid doorbell automation template")
    }
    let path = "api/config/automation/config/\(id)"
    let data = try await request(at: endpoint, path: path, token: token, allowMissing: true)
    let existing = (try? JSONSerialization.jsonObject(with: data)) as? JSON ?? [:]
    // Upgrade the actions without replacing the household's triggers with a cached device list.
    if !refreshTriggers, let triggers = existing["triggers"] as? [JSON] {
      guard !(existing["actions"] as? NSArray ?? []).isEqual(config["actions"]) else { return }
      config["triggers"] = triggers
      _ = try await request(at: endpoint, path: path, token: token, json: config)
      return
    }
    var ringTriggers: [String: JSON] = [:]
    for bell in doorbells {
      for entity in bell.triggers {
        ringTriggers[entity] = bell.automationTrigger(for: entity, id: entity)
      }
    }
    if ringTriggers.isEmpty, existing["triggers"] != nil { return }
    config["triggers"] = dispatchTriggers + ringTriggers.keys.sorted().compactMap { ringTriggers[$0] }
    let current = existing as NSDictionary
    if config.allSatisfy({ key, value in
      key == "id" || (value as? NSObject)?.isEqual(current[key]) == true
    }) { return }
    _ = try await request(at: endpoint, path: path, token: token, json: config)
  }

  func postCallEvent(_ data: JSON) async throws {
    guard !pendingDisconnect else { return }
    let token = try await accessToken()
    let endpoint = try await reachableEndpoint(token: token)
    _ = try await request(at: endpoint, path: "api/events/doorbell_companion_call",
                          token: token, json: data)
  }

  /// Asks Home Assistant to add the intercom to the next camera session. It waits for 15 seconds.
  func requestTalk(camera: String) async throws {
    guard !pendingDisconnect else { throw DoorbellCompanionError("Sign in to Home Assistant first") }
    let token = try await accessToken()
    let endpoint = try await reachableEndpoint(token: token)
    _ = try await request(at: endpoint, path: "api/events/doorbell_join_talk",
                          token: token, json: ["camera_entity_id": camera])
  }

  func testPush(bell: Doorbell) async throws {
    let token = try await accessToken()
    let endpoint = try await reachableEndpoint(token: token)
    var payload = pushPayload(for: bell)
    var data = payload["data"] as? JSON ?? [:]
    data["event_ms"] = String(Int(Date().timeIntervalSince1970 * 1000))
    payload["data"] = data
    _ = try await request(at: endpoint, path: "api/services/notify/\(notifyService)",
                          token: token, json: payload)
  }

  private func pushPayload(for bell: Doorbell) -> JSON {
    ["title": bell.name, "message": "Someone is at the door", "data": [
      "type": "doorbell_ring", "camera_entity_id": bell.camera, "doorbell_name": bell.name,
    ]]
  }

  func disconnect(forceLocal: Bool = false) async throws {
    guard let credentials else { return }
    if !forceLocal {
      let endpoint: URL
      if let pending = credentials.pendingRevocation {
        endpoint = pending
      } else {
        let token: String
        do {
          token = try await accessToken(forceRefresh: true)
        } catch is HARefreshRejectedError {
          // Home Assistant already rejected this refresh token (for example, after a backup restore).
          try clearLocalSession()
          return
        }
        endpoint = try await reachableEndpoint(token: token)
        let entryID = try await registrationEntryID(at: endpoint, token: token)
        if let entryID {
          try await deleteRegistration(at: endpoint, token: token, entryID: entryID)
        }
        // The server may already have revoked the token when a retry runs.
        var pending = self.credentials ?? credentials
        pending.pendingRevocation = endpoint
        try saveStoredCredentials(pending)
        self.credentials = pending
      }

      guard await revokeSession(at: [endpoint] + endpoints.filter { $0 != endpoint }, token: credentials.refreshToken) else {
        throw DoorbellCompanionError("Could not revoke the Home Assistant session. Check the connection and try Disconnect again.")
      }
    }
    try clearLocalSession()
  }

  private func clearLocalSession() throws {
    try deleteStoredCredentials()
    refreshTask?.cancel()
    self.credentials = nil
    doorbells = []
    availableActions = []
    globalActions = []
    actionIcons = [:]
    localURL = nil
    externalURL = nil
    instanceID = nil
    localVerifier.clear()
    deviceRegistration = nil
    registeredPushToken = nil
    registrationServer = nil
    for key in ["doorbells", "available_actions", "global_actions", "action_icons", "local_url", "external_url", "instance_id", "ice_servers", "ice_servers_time",
                "synced_doorbell_subscription", "registration", "registered_push_token",
                "registration_server"] {
      defaults.removeObject(forKey: key)
    }
  }

  private func registrationEntryID(at endpoint: URL, token: String) async throws -> String? {
    var hassDeviceID: String?
    if let registration = deviceRegistration {
      do {
        let data = try await request(at: endpoint, path: "api/webhook/\(registration)", json: ["type": "get_config"])
        if !data.isEmpty {
          let config = try? JSONSerialization.jsonObject(with: data) as? JSON
          guard let id = config?["hass_device_id"] as? String, !id.isEmpty else {
            throw DoorbellCompanionError("Home Assistant did not identify the phone registration")
          }
          hassDeviceID = id
        }
      } catch let error as HAHTTPError where error.status == 404 || error.status == 410 {
        // Home Assistant may have removed the registration already.
      }
    }
    let socket = try await authorizedSocket(at: endpoint, token: token, session: session)
    defer { socket.close() }
    guard let devices = try await socket.command("config/device_registry/list") as? [JSON] else {
      throw DoorbellCompanionError("Could not read the Home Assistant device registry")
    }
    let matching = devices.filter { device in
      (device["identifiers"] as? [[String]])?.contains(["mobile_app", deviceID]) == true
    }
    if hassDeviceID == nil, matching.isEmpty { return nil }
    guard let hassDeviceID, let device = matching.first(where: { $0["id"] as? String == hassDeviceID }) else {
      throw DoorbellCompanionError("Could not verify that the Home Assistant registration belongs to this phone")
    }
    let entries = device["config_entries"] as? [String]
    let entryID = entries.map { $0.count == 1 ? $0[0] : "" } ?? device["config_entry_id"] as? String
    guard let entryID, !entryID.isEmpty else {
      throw DoorbellCompanionError("Could not identify the phone's Mobile App entry in Home Assistant")
    }
    return entryID
  }

  private func deleteRegistration(at endpoint: URL, token: String, entryID: String) async throws {
    do {
      _ = try await request(at: endpoint, path: "api/config/config_entries/entry/\(entryID)",
                            token: token, method: "DELETE", allowMissing: true)
    } catch let error as HAHTTPError where error.status == 401 || error.status == 403 {
      throw DoorbellCompanionError("A Home Assistant administrator must remove the phone registration")
    } catch {
      throw DoorbellCompanionError("Could not remove the phone registration. \(error.localizedDescription)")
    }
  }

  private func revokeSession(at endpoints: [URL], token: String) async -> Bool {
    for endpoint in endpoints {
      do {
        let request = formRequest(at: endpoint, path: "auth/revoke", fields: ["token": token])
        let (data, response) = try await perform(request, at: endpoint)
        let status = (response as? HTTPURLResponse)?.statusCode
        if status == 200, data.isEmpty { return true }
        if status == 404 || status == 405 {
          let legacy = formRequest(at: endpoint, path: "auth/token", fields: ["token": token, "action": "revoke"])
          let (data, response) = try await perform(legacy, at: endpoint)
          if (response as? HTTPURLResponse)?.statusCode == 200, data.isEmpty { return true }
        }
      } catch {
        if Task.isCancelled { return false }
      }
    }
    return false
  }

  /// Races all deduplicated endpoints in parallel so cellular doesn't wait for a dead LAN timeout.
  private func reachableEndpoint(token: String) async throws -> URL {
    let candidates = endpoints
    guard !candidates.isEmpty else { throw DoorbellCompanionError("Home Assistant is unreachable") }
    if candidates.count == 1 {
      _ = try await request(at: candidates[0], path: "api/", token: token)
      return candidates[0]
    }
    let winner = await withTaskGroup(of: URL?.self, returning: URL?.self) { group in
      for endpoint in candidates {
        group.addTask { @MainActor [self] in
          guard (try? await self.request(at: endpoint, path: "api/", token: token)) != nil else { return nil }
          return endpoint
        }
      }
      for await result in group {
        if let result {
          group.cancelAll()
          return result
        }
      }
      return nil
    }
    try Task.checkCancellation()
    guard let winner else { throw DoorbellCompanionError("Home Assistant is unreachable") }
    return winner
  }

  func doorbellPreview(camera: String) async throws -> Data? {
    guard !pendingDisconnect, doorbells.contains(where: { $0.camera == camera && $0.enabled }) else {
      return nil
    }
    let token = try await accessToken()
    let candidates = endpoints
    let endpoint = candidates.count == 1 ? candidates[0] : try await reachableEndpoint(token: token)
    return try await snapshot(at: endpoint, camera: camera, token: token)
  }

  func snapshot(at endpoint: URL, camera: String, token: String) async throws -> Data {
    try await request(at: endpoint, path: "api/camera_proxy/\(camera)", token: token)
  }

  /// Plain-HTTP addresses other than the sign-in URL must confirm the Home Assistant instance ID over mDNS
  /// before they receive credentials. HTTPS requests in the same race never wait.
  private func perform(_ request: URLRequest, at endpoint: URL) async throws -> (Data, URLResponse) {
    guard await verifyLocalEndpoint(endpoint) else { throw URLError(.cannotConnectToHost) }
    return try await session.data(for: request)
  }

  private func verifyLocalEndpoint(_ endpoint: URL) async -> Bool {
    guard Self.needsVerification(endpoint, signInURL: url) else { return true }
    guard let host = endpoint.host, !host.isEmpty else { return false }
    guard let instanceID, !instanceID.isEmpty else {
      fetchInstanceIDInBackground()
      return false
    }
    return await localVerifier.isVerified(host: host, instanceID: instanceID)
  }

  private func unverifiedLocalTargets() -> [(host: String, instanceID: String)] {
    guard let instanceID, !instanceID.isEmpty else { return [] }
    return endpoints.compactMap { endpoint in
      guard Self.needsVerification(endpoint, signInURL: url),
            let host = endpoint.host, !host.isEmpty else { return nil }
      return (host: host, instanceID: instanceID)
    }
  }

  /// Installs from before local verification have no instance ID; fetch it in the background, at most once a minute.
  private func fetchInstanceIDInBackground() {
    guard instanceID == nil, let registration = deviceRegistration, !registration.isEmpty else { return }
    let now = ProcessInfo.processInfo.systemUptime
    guard now - instanceIDFetchedAt >= 60 else { return }
    instanceIDFetchedAt = now
    let trusted = endpoints.filter { !Self.needsVerification($0, signInURL: url) }
    guard !trusted.isEmpty else { return }
    Task { @MainActor [weak self] in
      guard let self else { return }
      for endpoint in trusted {
        await self.saveInstanceID(at: endpoint, registration: registration)
        if self.instanceID != nil { break }
      }
    }
  }

  nonisolated static func needsVerification(_ endpoint: URL, signInURL: URL?) -> Bool {
    guard endpoint.scheme?.lowercased() == "http" else { return false }
    guard let endpointOrigin = origin(of: endpoint) else { return true }
    return endpointOrigin != signInURL.flatMap(origin(of:))
  }

  nonisolated static func origin(of url: URL) -> String? {
    guard let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased(), !host.isEmpty else {
      return nil
    }
    let port = url.port ?? (scheme == "https" ? 443 : 80)
    return "\(scheme)://\(host):\(port)"
  }

  private func saveInstanceID(at endpoint: URL, registration: String) async {
    guard let data = try? await request(at: endpoint, path: "api/webhook/\(registration)", json: ["type": "get_config"]),
          let config = (try? JSONSerialization.jsonObject(with: data)) as? JSON,
          let id = config["instance_id"] as? String, !id.isEmpty else { return }
    instanceID = id
    defaults.set(id, forKey: "instance_id")
    localVerifier.precheck()
  }

  private func saveDoorbells() {
    defaults.set(try? JSONEncoder().encode(doorbells), forKey: "doorbells")
  }

  private func request(at url: URL, path: String, token: String? = nil, json: JSON? = nil,
                       method: String? = nil, allowMissing: Bool = false) async throws -> Data {
    var request = URLRequest(url: url.appendingPathComponent(path), timeoutInterval: 8)
    request.httpMethod = method ?? (json == nil ? "GET" : "POST")
    if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
    if let json {
      request.setValue("application/json", forHTTPHeaderField: "Content-Type")
      request.httpBody = try JSONSerialization.data(withJSONObject: json)
    }
    let (data, response) = try await perform(request, at: url)
    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
    // The automation editor returns 400 for an automation that is already absent.
    let missingAutomation = allowMissing && status == 400 && path.hasPrefix("api/config/automation/") &&
      (try? JSONSerialization.jsonObject(with: data) as? JSON)?["message"] as? String == "Resource not found"
    guard (200..<300).contains(status) || (allowMissing && status == 404) || missingAutomation else {
      // Webhook IDs are credentials. Avoid including the request URL in an error.
      throw HAHTTPError(status: status, path: path.hasPrefix("api/webhook/") ? "registration" : path)
    }
    return data
  }

  private func formRequest(at url: URL, path: String, fields: [String: String]) -> URLRequest {
    var request = URLRequest(url: url.appendingPathComponent(path), timeoutInterval: 8)
    request.httpMethod = "POST"
    request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
    let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
    request.httpBody = Data(fields.map { key, value in
      "\(key)=\(value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")"
    }.joined(separator: "&").utf8)
    return request
  }

  private func tokenResponse(url: URL, fields: [String: String]) async throws -> JSON {
    let request = formRequest(at: url, path: "auth/token", fields: fields)
    // Sign-in uses the URL as entered. Token refreshes go through the local-address check.
    let result: (Data, URLResponse)
    if fields["grant_type"] == "authorization_code" {
      result = try await session.data(for: request)
    } else {
      result = try await perform(request, at: url)
    }
    let (data, response) = result
    if fields["grant_type"] == "refresh_token", (response as? HTTPURLResponse)?.statusCode == 400,
       let body = (try? JSONSerialization.jsonObject(with: data)) as? JSON,
       body["error"] as? String == "invalid_grant" {
      throw HARefreshRejectedError()
    }
    guard let response = response as? HTTPURLResponse, (200..<300).contains(response.statusCode),
          let result = try JSONSerialization.jsonObject(with: data) as? JSON else {
      throw DoorbellCompanionError("Home Assistant sign-in failed")
    }
    return result
  }

  private static let keychainQuery: [String: Any] = [
    kSecClass as String: kSecClassGenericPassword,
    kSecAttrService as String: "nl.niek.doorbellcompanion.home-assistant",
    kSecAttrAccount as String: "oauth",
  ]

  private static func loadCredentials() -> HACredentials? {
    var query = keychainQuery
    query[kSecReturnData as String] = true
    var item: CFTypeRef?
    guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
          let data = item as? Data else { return nil }
    return try? JSONDecoder().decode(HACredentials.self, from: data)
  }

  private static func saveCredentials(_ credentials: HACredentials) throws {
    let data = try JSONEncoder().encode(credentials)
    let attributes: [String: Any] = [
      kSecValueData as String: data,
      kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
    ]
    var status = SecItemUpdate(keychainQuery as CFDictionary, attributes as CFDictionary)
    if status == errSecItemNotFound {
      status = SecItemAdd(keychainQuery.merging(attributes) { _, new in new } as CFDictionary, nil)
    }
    guard status == errSecSuccess else { throw DoorbellCompanionError("Could not save Home Assistant sign-in") }
  }

  private static func deleteCredentials() throws {
    let status = SecItemDelete(keychainQuery as CFDictionary)
    guard status == errSecSuccess || status == errSecItemNotFound else {
      throw DoorbellCompanionError("Could not clear this phone's Home Assistant sign-in. Try Disconnect again.")
    }
  }
}

@MainActor
final class HASocket {
  private let task: URLSessionWebSocketTask
  private var nextID = 0

  init(baseURL: URL, session: URLSession) {
    var components = URLComponents(url: baseURL.appendingPathComponent("api/websocket"),
                                   resolvingAgainstBaseURL: false)!
    components.scheme = baseURL.scheme == "http" ? "ws" : "wss"
    task = session.webSocketTask(with: URLRequest(url: components.url!, timeoutInterval: 8))
    task.resume()
  }

  func close() { task.cancel(with: .goingAway, reason: nil) }

  func send(_ object: JSON) async throws {
    let data = try JSONSerialization.data(withJSONObject: object)
    try await task.send(.string(String(decoding: data, as: UTF8.self)))
  }

  func receive() async throws -> JSON {
    try await withTaskCancellationHandler {
      let data: Data
      switch try await task.receive() {
      case .string(let value): data = Data(value.utf8)
      case .data(let value): data = value
      @unknown default: throw DoorbellCompanionError("Unknown Home Assistant WebSocket response")
      }
      guard let result = try JSONSerialization.jsonObject(with: data) as? JSON else {
        throw DoorbellCompanionError("Invalid Home Assistant WebSocket response")
      }
      return result
    } onCancel: {
      task.cancel(with: .goingAway, reason: nil)
    }
  }

  func command(_ type: String, fields: JSON = [:]) async throws -> Any? {
    let results = try await pipeline([(type: type, fields: fields, required: true)])
    return results.first ?? nil
  }

  /// Sends all commands immediately and collects their results in a single RTT.
  func pipeline(_ requests: [(type: String, fields: JSON, required: Bool)]) async throws -> [Any?] {
    guard !requests.isEmpty else { return [] }
    var idToIndex: [Int: Int] = [:]
    for (index, req) in requests.enumerated() {
      let id = try await sendCommand(req.type, fields: req.fields)
      idToIndex[id] = index
    }
    var results = Array<Any?>(repeating: nil, count: requests.count)
    var remaining = idToIndex.count
    while remaining > 0 {
      try Task.checkCancellation()
      let message = try await receive()
      guard message["type"] as? String == "result",
            let id = message["id"] as? Int,
            let index = idToIndex.removeValue(forKey: id) else { continue }
      remaining -= 1
      if message["success"] as? Bool == true {
        results[index] = message["result"]
      } else if requests[index].required {
        throw DoorbellCompanionError("Home Assistant rejected \(requests[index].type)")
      }
    }
    return results
  }

  func sendCommand(_ type: String, fields: JSON) async throws -> Int {
    nextID += 1
    let id = nextID
    var message = fields
    message["type"] = type
    message["id"] = id
    try await send(message)
    return id
  }
}

/// Confirms that a plain-HTTP address is the signed-in Home Assistant before it receives credentials.
/// Home Assistant's mDNS service record includes `uuid=<instance ID>`. Results are cached for the active
/// network path, prechecked on network changes, cleared when the app enters the background (so suspension
/// never carries trust to another Wi-Fi), and coalesced across concurrent callers.
@MainActor
final class LocalHomeAssistant {
  private static let backgroundNotification = Notification.Name("UIApplicationDidEnterBackgroundNotification")

  @MainActor
  private final class ProbeEntry {
    let generation: Int
    var task: Task<Void, Never>?
    private var continuations: [UUID: CheckedContinuation<Bool, Never>] = [:]
    private var result: Bool?
    private let onEmptyCancel: () -> Void

    init(generation: Int, onEmptyCancel: @escaping () -> Void) {
      self.generation = generation
      self.onEmptyCancel = onEmptyCancel
    }

    func wait() async -> Bool {
      if let result { return result }
      if Task.isCancelled { return false }
      let id = UUID()
      return await withTaskCancellationHandler {
        await withCheckedContinuation { continuation in
          if let result {
            continuation.resume(returning: result)
          } else if Task.isCancelled {
            continuation.resume(returning: false)
          } else {
            continuations[id] = continuation
          }
        }
      } onCancel: {
        Task { @MainActor in
          self.cancelWaiter(id)
        }
      }
    }

    private func cancelWaiter(_ id: UUID) {
      if let continuation = continuations.removeValue(forKey: id) {
        continuation.resume(returning: false)
      }
      if continuations.isEmpty && result == nil {
        task?.cancel()
        result = false
        onEmptyCancel()
      }
    }

    func resolve(_ value: Bool) {
      guard result == nil else { return }
      result = value
      let pending = continuations.values
      continuations.removeAll()
      for continuation in pending {
        continuation.resume(returning: value)
      }
    }

    func cancelAll() {
      task?.cancel()
      resolve(false)
    }
  }

  private let monitor = NWPathMonitor()
  private let monitorQueue = DispatchQueue(label: "nl.niek.doorbellcompanion.local-network")
  private var watching = false
  private var currentPath: NWPath?
  private var generation = 0
  private var verified: [String: TimeInterval] = [:]
  private var inFlight: [String: ProbeEntry] = [:]
  private var targetsProvider: (() -> [(host: String, instanceID: String)])?
  private var backgroundObserver: NSObjectProtocol?

  var port: UInt16 = 5353
  var retryDelaysNs: [UInt64] = [0, 100_000_000, 300_000_000]
  var probeTimeoutNs: UInt64 = 800_000_000
  var cacheTTL: TimeInterval = 30

  deinit {
    monitor.cancel()
    if let backgroundObserver {
      NotificationCenter.default.removeObserver(backgroundObserver)
    }
  }

  func watch(targets: @escaping () -> [(host: String, instanceID: String)]) {
    targetsProvider = targets
    guard !watching else { return }
    watching = true
    backgroundObserver = NotificationCenter.default.addObserver(
      forName: Self.backgroundNotification, object: nil, queue: .main
    ) { [weak self] _ in
      Task { @MainActor in self?.clear() }
    }
    monitor.pathUpdateHandler = { [weak self] path in
      Task { @MainActor in self?.handlePathUpdate(path) }
    }
    monitor.start(queue: monitorQueue)
  }

  func precheck() {
    guard let targets = targetsProvider?() else { return }
    for target in targets where !target.instanceID.isEmpty {
      Task { @MainActor [weak self] in
        _ = await self?.isVerified(host: target.host, instanceID: target.instanceID)
      }
    }
  }

  func clear() {
    generation += 1
    verified.removeAll()
    let active = inFlight.values
    inFlight.removeAll()
    for entry in active { entry.cancelAll() }
  }

  func isVerified(host: String, instanceID: String) async -> Bool {
    guard !host.isEmpty, !instanceID.isEmpty, !Task.isCancelled else { return false }
    if watching {
      let livePath = monitor.currentPath
      if let currentPath, livePath != currentPath {
        handlePathUpdate(livePath)
      }
    }
    let key = "\(host.lowercased())/\(instanceID)"
    let now = ProcessInfo.processInfo.systemUptime
    if let verifiedAt = verified[key], now - verifiedAt < cacheTTL {
      return true
    }
    if let existing = inFlight[key] {
      return await existing.wait()
    }
    let started = generation
    var entryRef: ProbeEntry?
    let entry = ProbeEntry(generation: started) { [weak self] in
      guard let self, let entryRef, self.inFlight[key] === entryRef else { return }
      self.inFlight.removeValue(forKey: key)
    }
    entryRef = entry
    inFlight[key] = entry
    let probePort = port
    let delays = retryDelaysNs
    let timeout = probeTimeoutNs
    entry.task = Task { [weak self] in
      let confirmed = await Self.probe(
        host: host, port: probePort, instanceID: instanceID, delaysNs: delays, timeoutNs: timeout
      )
      guard let self else {
        entry.resolve(false)
        return
      }
      if self.inFlight[key] === entry {
        self.inFlight.removeValue(forKey: key)
      }
      // A check that started before a network or lifecycle change says nothing about the current network.
      let valid = confirmed && self.generation == started
      if valid {
        self.verified[key] = ProcessInfo.processInfo.systemUptime
      }
      entry.resolve(valid)
    }
    return await entry.wait()
  }

  private func handlePathUpdate(_ path: NWPath) {
    if currentPath == nil {
      currentPath = path
      if path.status == .satisfied { precheck() }
      return
    }
    guard path != currentPath else { return }
    currentPath = path
    clear()
    if path.status == .satisfied { precheck() }
  }

  /// Sends staggered legacy-unicast mDNS PTR queries on fresh UDP sockets so a dropped first packet recovers quickly.
  nonisolated static func probe(
    host: String,
    port: UInt16 = 5353,
    instanceID: String,
    delaysNs: [UInt64] = [0, 100_000_000, 300_000_000],
    timeoutNs: UInt64 = 800_000_000
  ) async -> Bool {
    let expected = expectedTxtEntry(instanceID)
    return await withTaskGroup(of: Bool?.self) { group in
      for delay in delaysNs {
        group.addTask {
          if delay > 0 {
            do { try await Task.sleep(nanoseconds: delay) }
            catch { return false }
          }
          return await queryOnce(host: host, port: port, expected: expected)
        }
      }
      group.addTask {
        try? await Task.sleep(nanoseconds: timeoutNs)
        return nil
      }
      var pending = delaysNs.count
      for await outcome in group {
        if outcome == true {
          group.cancelAll()
          return true
        }
        if outcome == nil {
          group.cancelAll()
          return false
        }
        pending -= 1
        if pending == 0 {
          group.cancelAll()
          return false
        }
      }
      return false
    }
  }

  nonisolated private static func queryOnce(host: String, port: UInt16, expected: Data) async -> Bool {
    guard !Task.isCancelled, let nwPort = NWEndpoint.Port(rawValue: port) else { return false }
    let queue = DispatchQueue(label: "nl.niek.doorbellcompanion.mdns-probe")
    let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .udp)
    let packet = buildQueryPacket()

    return await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        queue.async {
          var resumed = false
          func finish(_ value: Bool) {
            guard !resumed else { return }
            resumed = true
            connection.stateUpdateHandler = nil
            connection.cancel()
            continuation.resume(returning: value)
          }
          if Task.isCancelled {
            finish(false)
            return
          }
          func receiveNext() {
            connection.receiveMessage { data, _, _, error in
              if let data, isMatchingReply(data, expected: expected) {
                finish(true)
              } else if error != nil {
                finish(false)
              } else if !resumed {
                receiveNext()
              }
            }
          }
          connection.stateUpdateHandler = { state in
            switch state {
            case .ready:
              // Arm receive before sending so a fast LAN reply cannot beat receiveMessage registration.
              receiveNext()
              connection.send(content: packet, completion: .contentProcessed { error in
                if error != nil { finish(false) }
              })
            case .waiting, .failed, .cancelled:
              finish(false)
            default:
              break
            }
          }
          connection.start(queue: queue)
        }
      }
    } onCancel: {
      connection.cancel()
    }
  }

  nonisolated static func buildQueryPacket(id: UInt16 = UInt16.random(in: 0...UInt16.max)) -> Data {
    var packet = Data([UInt8(id >> 8), UInt8(id & 0xff), 0, 0, 0, 1, 0, 0, 0, 0, 0, 0])
    for label in ["_home-assistant", "_tcp", "local"] {
      packet.append(UInt8(label.utf8.count))
      packet.append(contentsOf: label.utf8)
    }
    packet.append(contentsOf: [0, 0, 12, 0, 1]) // PTR, IN
    return packet
  }

  nonisolated static func expectedTxtEntry(_ instanceID: String) -> Data {
    let raw = Data("uuid=\(instanceID)".utf8)
    return raw.count <= 255 ? Data([UInt8(raw.count)]) + raw : raw
  }

  nonisolated static func isMatchingReply(_ packet: Data, expected: Data) -> Bool {
    guard packet.count >= 12, (packet[packet.startIndex + 2] & 0x80) != 0 else { return false }
    return packet.dropFirst(12).range(of: expected) != nil
  }
}
