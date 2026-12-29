import AVFoundation
import Network
import UIKit
import WebRTC

private final class NoOpVideoEncoderFactory: NSObject, RTCVideoEncoderFactory {
  func createEncoder(_ info: RTCVideoCodecInfo) -> (any RTCVideoEncoder)? { nil }
  func supportedCodecs() -> [RTCVideoCodecInfo] { [] }
}

@MainActor
final class CameraCall: NSObject, RTCPeerConnectionDelegate {
  private(set) var bell: Doorbell
  private var refreshTalkback: Bool
  private let home: HomeAssistant
  private var audioActive = false
  private static let factory = RTCPeerConnectionFactory(
    encoderFactory: NoOpVideoEncoderFactory(),
    decoderFactory: RTCDefaultVideoDecoderFactory()
  )
  private var connection: RTCPeerConnection?
  private var socket: HASocket?
  private var connectionTask: Task<Void, Never>?
  private var connectionTimeout: Task<Void, Never>?
  private var disconnectTimeout: Task<Void, Never>?
  private var retryTask: Task<Void, Never>?
  private var snapshotTask: Task<Void, Never>?
  private var attempt = 0
  private var automaticRetryUsed = false
  private var iceConnected = false
  private var sessionID: String?
  private var localCandidates: [RTCIceCandidate] = []
  private var remoteCandidates: [RTCIceCandidate] = []
  private var remoteDescriptionSet = false
  private var audioSender: RTCRtpSender?
  private var dataChannel: RTCDataChannel?
  private var microphone: RTCAudioTrack?
  private var acceptsAudio = false
  private var answered = false
  private(set) var muted = false
  /// Live View starts without the intercom. It joins when the user taps Talk.
  private enum Talk { case off, requesting, connecting, on }
  private let liveView: Bool
  private var talk = Talk.off
  private var talkTask: Task<Void, Never>?
  var showsTalk: Bool { liveView && talk != .on }
  var talkPending: Bool { talk == .requesting || talk == .connecting }
  /// The call screen keeps the last picture until the next session draws one.
  private(set) var keepsPicture = false
  var talkDidFail: (() -> Void)?
  private let startedAt = ProcessInfo.processInfo.systemUptime
  private var firstFrameLogged = false
  private(set) var video: RTCVideoTrack?
  private(set) var snapshot: UIImage?
  private(set) var status = "Connecting camera…"
  private(set) var canMute = false
  private(set) var canRetry = false
  var didChange: (() -> Void)?
  /// Called once with the bytes of the first snapshot that loads and decodes.
  var snapshotReady: ((Data) -> Void)?

  static func warmUp() {
    DispatchQueue.global(qos: .utility).async {
      _ = Self.factory
    }
  }

  init(
    bell: Doorbell,
    home: HomeAssistant,
    refreshTalkback: Bool = false,
    liveView: Bool = false,
    workerTimeMs: Int64? = nil,
    eventTimeMs: Int64? = nil
  ) {
    self.bell = bell
    self.home = home
    self.refreshTalkback = refreshTalkback
    self.liveView = liveView
    super.init()
    let wallMs = Int64(Date().timeIntervalSince1970 * 1000)
    NSLog("Doorbell Companion timing: push_received elapsed_ms=0 wall_ms=%lld event_ms=%lld worker_ms=%lld",
          wallMs, eventTimeMs ?? 0, workerTimeMs ?? 0)
  }

  func start() {
    guard connectionTask == nil else { return }
    let current = attempt
    connectionTask = Task { [weak self] in
      guard let self else { return }
      do {
        try await self.connect(attempt: current)
      } catch {
        guard !Task.isCancelled, self.attempt == current else { return }
        NSLog("Doorbell Companion camera: %@", error.localizedDescription)
        // ICE drives teardown when an established peer loses media connectivity.
        guard !self.iceConnected else { return }
        let requiresSignIn = error is HARefreshRejectedError || error is HAAuthRejectedError
        self.connectionFailed(requiresSignIn ? "Sign in to Home Assistant again" : error.localizedDescription,
                              retryable: Self.isConnectionError(error), requiresSignIn: requiresSignIn)
      }
    }
  }

  private static func isConnectionError(_ error: Error) -> Bool {
    if error is HAWebSocketUnavailableError { return true }
    if let failure = error as? HARefreshFailedError { return failure.retryable }
    return isHomeAssistantTransportError(error)
  }

  private func connectionFailed(_ message: String, retryable: Bool, requiresSignIn: Bool = false) {
    mark("camera_connection_failed")
    if talk == .connecting {
      // Go back to video only.
      keepsPicture = true
      failTalk()
      resetConnection()
      restart()
      return
    }
    keepsPicture = false
    resetConnection()
    guard retryable, !automaticRetryUsed else {
      showFailure(message, canRetry: !requiresSignIn)
      return
    }
    automaticRetryUsed = true
    status = "Reconnecting camera…"
    retryTask = Task { [weak self] in
      let monitor = NWPathMonitor()
      monitor.start(queue: .global(qos: .utility))
      defer { monitor.cancel() }
      let deadline = ProcessInfo.processInfo.systemUptime + 15
      try? await Task.sleep(nanoseconds: 1_000_000_000)
      while !Task.isCancelled {
        if monitor.currentPath.status == .satisfied {
          self?.reconnect()
          return
        }
        if ProcessInfo.processInfo.systemUptime >= deadline {
          self?.showFailure("Could not reach Home Assistant")
          return
        }
        try? await Task.sleep(nanoseconds: 500_000_000)
      }
    }
    didChange?()
  }

  private func showFailure(_ message: String, canRetry: Bool = true) {
    retryTask = nil
    status = message
    self.canRetry = canRetry
    didChange?()
  }

  func retry() {
    guard canRetry else { return }
    automaticRetryUsed = false
    reconnect()
  }

  // The server forgets a Talk request, so each new session asks again.
  private func reconnect() {
    if talk == .off { restart() } else { requestTalk() }
  }

  private func restart() {
    retryTask = nil
    canRetry = false
    status = "Reconnecting camera…"
    mark("camera_reconnect_start")
    didChange?()
    start()
  }

  func startTalk() {
    guard liveView, talk == .off else { return }
    muted = false
    requestTalk()
  }

  /// Asks for the intercom, then replaces the camera session.
  private func requestTalk() {
    talkTask?.cancel()
    talk = .requesting
    didChange?()
    talkTask = Task { [weak self, home, camera = bell.camera] in
      var accepted = true
      do { try await home.requestTalk(camera: camera) } catch {
        NSLog("Doorbell Companion talk: %@", error.localizedDescription)
        accepted = false
      }
      guard !Task.isCancelled, let self else { return }
      if accepted {
        talk = .connecting
        keepsPicture = true
        retryTask?.cancel()
        requestMicrophoneIfNeeded()
        resetConnection()
        restart()
      } else {
        failTalk()
        // Keep the running session. Without one, connect video only.
        if connectionTask == nil {
          retryTask?.cancel()
          restart()
        }
      }
    }
  }

  private func failTalk() {
    talk = .off
    talkDidFail?()
    didChange?()
  }

  /// False for a video-only session: the server left the audio section out or inactive.
  private static func answerHasAudio(_ sdp: String) -> Bool {
    var audio = false
    var found = false
    for line in sdp.components(separatedBy: .newlines) {
      if line.hasPrefix("m=") {
        audio = line.hasPrefix("m=audio ") && !line.hasPrefix("m=audio 0 ")
        found = found || audio
      } else if audio && line == "a=inactive" {
        return false
      }
    }
    return found
  }

  private func buildPeerAndOffer(iceServers serverData: [JSON],
                                 dataChannel dataChannelLabel: String?,
                                 attempt current: Int) async throws -> (RTCPeerConnection, String) {
    try requireAttempt(current)
    let configuration = RTCConfiguration()
    configuration.sdpSemantics = .unifiedPlan
    configuration.bundlePolicy = .maxBundle
    configuration.rtcpMuxPolicy = .require
    configuration.continualGatheringPolicy = .gatherContinually
    configuration.iceCandidatePoolSize = 1
    configuration.iceServers = serverData.compactMap {
      let urls = $0["urls"] as? [String] ?? ($0["urls"] as? String).map { [$0] } ?? []
      guard !urls.isEmpty else { return nil }
      return RTCIceServer(urlStrings: urls, username: $0["username"] as? String,
                          credential: $0["credential"] as? String)
    }
    if configuration.iceServers.isEmpty {
      configuration.iceServers = [
        RTCIceServer(urlStrings: ["stun:stun.home-assistant.io:3478", "stun:stun.cloudflare.com:3478"]),
      ]
    }
    let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
    guard let connection = Self.factory.peerConnection(with: configuration, constraints: constraints,
                                                        delegate: self) else {
      throw DoorbellCompanionError("Could not start WebRTC")
    }
    self.connection = connection
    let video = RTCRtpTransceiverInit()
    video.direction = .recvOnly
    let audio = Self.audioConfiguration(talkback: bell.talkback)
    if let dataChannelLabel {
      // Nest WebRTC cameras need audio, video and data channel sections, in that order.
      // libwebrtc always puts the data channel section last in the first offer.
      audioSender = connection.addTransceiver(of: .audio, init: audio)?.sender
      connection.addTransceiver(of: .video, init: video)
      dataChannel = connection.dataChannel(forLabel: dataChannelLabel, configuration: RTCDataChannelConfiguration())
    } else {
      connection.addTransceiver(of: .video, init: video)
      audioSender = connection.addTransceiver(of: .audio, init: audio)?.sender
    }

    let offer = try await connection.offer(for: constraints)
    try requireAttempt(current)
    try await connection.setLocalDescription(offer)
    try requireAttempt(current)
    mark("local_sdp_ready")
    return (connection, offer.sdp)
  }

  private func requireAttempt(_ current: Int) throws {
    try Task.checkCancellation()
    guard attempt == current else { throw CancellationError() }
  }

  private func connect(attempt current: Int) async throws {
    try requireAttempt(current)
    let endpoints = home.endpoints
    guard !endpoints.isEmpty else { throw DoorbellCompanionError("Sign in to Home Assistant first") }
    let tokenTask = Task { [home] in try await home.accessToken() }
    defer { tokenTask.cancel() }

    snapshotTask = Task { [weak self] in
      guard let self, let token = try? await tokenTask.value, !Task.isCancelled else { return }
      let data = await withTaskGroup(of: Data?.self, returning: Data?.self) { group in
        for endpoint in endpoints {
          group.addTask { @MainActor [home = self.home, bell = self.bell] in
            try? await home.snapshot(at: endpoint, camera: bell.camera, token: token)
          }
        }
        for await candidate in group {
          if let candidate {
            group.cancelAll()
            return candidate
          }
        }
        return nil
      }
      guard !Task.isCancelled, let data, let decoded = UIImage(data: data) else { return }
      // Turned here once, so the call screen and the notifications get the same picture.
      let (image, bytes) = CameraRotation.apply(to: decoded, data: data)
      let ready = snapshotReady
      snapshotReady = nil
      ready?(bytes)
      guard !firstFrameLogged else { return }
      snapshot = image
      mark("snapshot_ready")
      didChange?()
    }

    // Overlap PeerConnection + offer creation with WebSocket connect when ICE servers are cached.
    let cachedIce = home.cachedICEServers()
    let prebuiltOffer: Task<(RTCPeerConnection, String), Error>? = cachedIce.map { servers in
      Task {
        let camera = self.home.selectedDoorbell(camera: self.bell.camera) ?? self.bell
        return try await self.buildPeerAndOffer(iceServers: servers, dataChannel: camera.dataChannel, attempt: current)
      }
    }
    defer { prebuiltOffer?.cancel() }

    let socket = try await home.firstAuthorizedSocket(endpoints: endpoints, tokenTask: tokenTask)
    do { try requireAttempt(current) } catch {
      socket.close()
      throw error
    }
    self.socket = socket
    mark("ha_auth_ok")

    // Authentication and token requests have their own deadlines.
    connectionTimeout = Task { [weak self] in
      try? await Task.sleep(nanoseconds: 12_000_000_000)
      guard !Task.isCancelled, let self, self.attempt == current, !self.iceConnected else { return }
      self.connectionFailed("Camera connection timed out", retryable: true)
    }

    let connection: RTCPeerConnection
    let offerSdp: String
    var configCommandID: Int?
    if let prebuiltOffer {
      (connection, offerSdp) = try await prebuiltOffer.value
      // Refresh ICE cache in the background while the offer is already in flight.
      configCommandID = try? await socket.sendCommand("camera/webrtc/get_client_config", fields: [
        "entity_id": bell.camera,
      ])
    } else {
      let config = try await socket.command("camera/webrtc/get_client_config", fields: [
        "entity_id": bell.camera,
      ]) as? JSON
      try requireAttempt(current)
      let serverData = (config?["configuration"] as? JSON)?["iceServers"] as? [JSON] ?? []
      home.saveICEServers(serverData)
      let dataChannelLabel = config?["dataChannel"] as? String
      home.saveDataChannel(dataChannelLabel, camera: bell.camera)
      (connection, offerSdp) = try await buildPeerAndOffer(iceServers: serverData, dataChannel: dataChannelLabel,
                                                           attempt: current)
    }

    try requireAttempt(current)
    let latestSdp = connection.localDescription?.sdp.isEmpty == false ? connection.localDescription!.sdp : offerSdp
    if latestSdp.contains("a=candidate:") {
      localCandidates.removeAll { latestSdp.contains($0.sdp) }
    }
    let offerID = try await socket.sendCommand("camera/webrtc/offer", fields: [
      "entity_id": bell.camera, "offer": latestSdp,
    ])
    mark("offer_sent")

    // Live View can use a cached offer immediately. Never wait for this optional reply to start video.
    var capabilityID: Int?
    if refreshTalkback {
      capabilityID = try? await socket.sendCommand("camera/capabilities", fields: ["entity_id": bell.camera])
    }

    while !Task.isCancelled {
      let message = try await socket.receive()
      try requireAttempt(current)
      let msgID = message["id"] as? Int
      if let id = capabilityID, msgID == id, message["type"] as? String == "result" {
        capabilityID = nil
        if applyLiveCapabilities(message) {
          // Audio direction is fixed in the offer. Rebuild once with the new direction.
          resetConnection()
          requestMicrophoneIfNeeded()
          reconnect()
          return
        }
        continue
      }
      if let configCommandID, msgID == configCommandID, message["type"] as? String == "result" {
        if let result = message["result"] as? JSON {
          if let servers = (result["configuration"] as? JSON)?["iceServers"] as? [JSON] {
            home.saveICEServers(servers)
          }
          // The offer is already in flight, so a changed data channel applies from the next call.
          home.saveDataChannel(result["dataChannel"] as? String, camera: bell.camera)
        }
        continue
      }
      guard msgID == offerID else { continue }
      if message["type"] as? String == "result" && message["success"] as? Bool == false {
        try handleSignalingError(DoorbellCompanionError("Home Assistant rejected the WebRTC offer"))
      }
      guard let event = message["event"] as? JSON else { continue }
      switch event["type"] as? String {
      case "session":
        sessionID = event["session_id"] as? String
        mark("ha_session")
        let candidates = localCandidates
        localCandidates.removeAll()
        for candidate in candidates {
          try requireAttempt(current)
          try await sendCandidate(candidate)
        }
      case "answer":
        guard let answer = event["answer"] as? String, !remoteDescriptionSet else { continue }
        acceptsAudio = Self.acceptsMicrophone(answer)
        try await connection.setRemoteDescription(RTCSessionDescription(type: .answer, sdp: answer))
        try requireAttempt(current)
        remoteDescriptionSet = true
        for candidate in remoteCandidates { try await connection.add(candidate) }
        try requireAttempt(current)
        remoteCandidates.removeAll()
        mark("remote_description_set")
        if talk == .connecting {
          if Self.answerHasAudio(answer) { talk = .on } else { failTalk() }
        }
        updateMicrophone()
      case "candidate":
        guard let data = event["candidate"] as? JSON, let sdp = data["candidate"] as? String,
              !sdp.isEmpty else { continue }
        let candidate = RTCIceCandidate(sdp: sdp,
                                        sdpMLineIndex: data["sdpMLineIndex"] as? Int32 ?? 0,
                                        sdpMid: data["sdpMid"] as? String ?? "0")
        if remoteDescriptionSet {
          do { try await connection.add(candidate) } catch {
            try requireAttempt(current)
            try handleSignalingError(error)
          }
        } else {
          remoteCandidates.append(candidate)
        }
      case "error":
        try handleSignalingError(DoorbellCompanionError(event["message"] as? String ?? "Home Assistant WebRTC error"))
      default:
        break
      }
    }
  }

  func applyLiveCapabilities(_ message: JSON) -> Bool {
    guard refreshTalkback, message["success"] as? Bool == true,
          let result = message["result"] as? JSON,
          let supported = result["two_way_audio"] as? Bool else { return false }
    refreshTalkback = false
    home.saveTalkback(supported, camera: bell.camera)
    guard bell.talkback != supported else { return false }
    bell.talkback = supported
    return true
  }

  func requestMicrophoneIfNeeded() {
    guard bell.talkback, AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined else { return }
    AVCaptureDevice.requestAccess(for: .audio) { [weak self] _ in
      Task { @MainActor in self?.updateMicrophone() }
    }
  }

  private func handleSignalingError(_ error: Error) throws {
    guard iceConnected else { throw error }
    NSLog("Doorbell Companion camera: %@", error.localizedDescription)
  }

  private func sendCandidate(_ candidate: RTCIceCandidate) async throws {
    guard let socket, let sessionID else {
      localCandidates.append(candidate)
      return
    }
    _ = try await socket.sendCommand("camera/webrtc/candidate", fields: [
      "entity_id": bell.camera, "session_id": sessionID,
      "candidate": ["candidate": candidate.sdp, "sdpMid": candidate.sdpMid ?? "0",
                    "sdpMLineIndex": candidate.sdpMLineIndex],
    ])
  }

  private static func acceptsMicrophone(_ sdp: String) -> Bool {
    var audio = false
    for line in sdp.components(separatedBy: .newlines) {
      if line.hasPrefix("m=") { audio = line.hasPrefix("m=audio ") && !line.hasPrefix("m=audio 0 ") }
      if audio && ["a=sendrecv", "a=recvonly"].contains(line) { return true }
    }
    return false
  }

  /// Buttons shown on the call screen for this doorbell.
  var actions: [HAAction] { home.actions(for: bell.camera) }

  func iconKey(for action: HAAction) -> String? { home.actionIcons[action.entityId] }

  func run(_ action: HAAction) async throws {
    try await home.runAction(action, for: bell)
  }

  func answer() {
    answered = true
    mark("answered")
    updateAudioSession()
  }

  func setAudioActive(_ active: Bool) {
    audioActive = active
    updateAudioSession()
  }

  private func updateAudioSession() {
    // The iOS audio unit handles both input and output. CallKit activation
    // alone must never start it for a still-ringing call.
    RTCAudioSession.sharedInstance().isAudioEnabled = answered && audioActive
    updateMicrophone()
  }

  func updateMicrophone() {
    let authorized = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    canMute = answered && audioActive && bell.talkback && acceptsAudio && authorized && audioSender != nil
    if canMute && !muted && microphone == nil {
      let source = Self.factory.audioSource(with: RTCMediaConstraints(
        mandatoryConstraints: nil, optionalConstraints: nil
      ))
      microphone = Self.factory.audioTrack(with: source, trackId: "ha-talkback-mic")
    }
    if let audioSender {
      Self.updateTalkback(sender: audioSender, microphone: microphone, enabled: canMute && !muted)
    }
    didChange?()
  }

  static func audioConfiguration(talkback: Bool) -> RTCRtpTransceiverInit {
    let audio = RTCRtpTransceiverInit()
    audio.direction = talkback ? .sendRecv : .recvOnly
    if talkback {
      // A fresh sendRecv sender can transmit captured audio with no track.
      // Block outgoing RTP before negotiation, including on reconnect.
      let encoding = RTCRtpEncodingParameters()
      encoding.isActive = false
      audio.sendEncodings = [encoding]
    }
    return audio
  }

  static func updateTalkback(sender: RTCRtpSender, microphone: RTCAudioTrack?, enabled: Bool) {
    // Disabling an attached track makes WebRTC restart the shared iOS audio unit,
    // interrupting playback. Detach only the sender and keep the receiver running.
    if enabled, let microphone {
      microphone.isEnabled = true
      if sender.track == nil { sender.track = microphone }
    } else {
      if sender.track != nil { sender.track = nil }
      microphone?.isEnabled = false
    }

    let send = enabled && microphone != nil
    let parameters = sender.parameters
    if parameters.encodings.contains(where: { $0.isActive != send }) {
      for encoding in parameters.encodings { encoding.isActive = send }
      sender.parameters = parameters
    }
  }

  func setMuted(_ next: Bool) {
    guard muted != next else { return }
    muted = next
    updateMicrophone()
  }

  func close() {
    mark("camera_closed")
    retryTask?.cancel()
    retryTask = nil
    talkTask?.cancel()
    talkTask = nil
    talkDidFail = nil
    keepsPicture = false
    resetConnection()
    audioActive = false
    RTCAudioSession.sharedInstance().isAudioEnabled = false
    snapshot = nil
    canRetry = false
    didChange = nil
    snapshotReady = nil
  }

  private func resetConnection() {
    attempt += 1
    connectionTask?.cancel()
    connectionTask = nil
    connectionTimeout?.cancel()
    connectionTimeout = nil
    disconnectTimeout?.cancel()
    disconnectTimeout = nil
    snapshotTask?.cancel()
    snapshotTask = nil
    socket?.close()
    dataChannel?.close()
    microphone?.isEnabled = false
    let previous = connection
    connection = nil
    previous?.close()
    socket = nil
    sessionID = nil
    localCandidates.removeAll()
    remoteCandidates.removeAll()
    remoteDescriptionSet = false
    iceConnected = false
    audioSender = nil
    dataChannel = nil
    microphone = nil
    acceptsAudio = false
    canMute = false
    video = nil
    firstFrameLogged = false
  }

  func renderedFirstFrame() {
    guard !firstFrameLogged else { return }
    firstFrameLogged = true
    keepsPicture = false
    snapshotTask?.cancel()
    snapshotTask = nil
    mark("first_frame")
  }

  private func mark(_ stage: String) {
    let elapsed = Int((ProcessInfo.processInfo.systemUptime - startedAt) * 1000)
    NSLog("Doorbell Companion timing: %@ elapsed_ms=%d", stage, elapsed)
  }

  nonisolated func peerConnection(_ peerConnection: RTCPeerConnection,
                                  didStartReceivingOn transceiver: RTCRtpTransceiver) {
    guard let track = transceiver.receiver.track as? RTCVideoTrack else { return }
    Task { @MainActor [weak self] in
      guard let self, self.connection === peerConnection else { return }
      self.video = track
      self.didChange?()
    }
  }

  nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {
    Task { @MainActor [weak self] in
      guard let self, self.connection === peerConnection else { return }
      try? await self.sendCandidate(candidate)
    }
  }

  nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {
    Task { @MainActor [weak self] in
      guard let self, self.connection === peerConnection else { return }
      self.disconnectTimeout?.cancel()
      self.disconnectTimeout = nil
      switch newState {
      case .connected, .completed:
        self.iceConnected = true
        self.connectionTimeout?.cancel()
        self.connectionTimeout = nil
        self.status = "Live"
        self.mark("ice_connected")
      case .disconnected:
        self.disconnectTimeout = Task { [weak self] in
          try? await Task.sleep(nanoseconds: 2_000_000_000)
          guard !Task.isCancelled, let self, self.connection === peerConnection else { return }
          self.connectionFailed("Camera connection interrupted", retryable: true)
        }
        return
      case .failed:
        self.connectionFailed("Remote media connection failed (NAT/ICE)", retryable: true)
        return
      default:
        return
      }
      self.didChange?()
    }
  }

  nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}
  nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
  nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
  nonisolated func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}
  nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {}
  nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
  nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {}
}

/// Degrees the app turns the camera picture clockwise, for a camera mounted on its side.
enum CameraRotation {
  private static let key = "cameraRotation"

  static var degrees: Int {
    get { UserDefaults.standard.object(forKey: key) as? Int ?? 90 }
    set {
      if [0, 90, 180, 270].contains(newValue) { UserDefaults.standard.set(newValue, forKey: key) }
    }
  }

  /// Returns the upright still picture and its encoded bytes. The pixels turn, not only the metadata.
  static func apply(to image: UIImage, data: Data) -> (UIImage, Data) {
    let orientation: UIImage.Orientation
    switch degrees {
    case 90: orientation = .right
    case 180: orientation = .down
    case 270: orientation = .left
    default: return (image, data)
    }
    guard let pixels = image.cgImage else { return (image, data) }
    let turned = UIImage(cgImage: pixels, scale: 1, orientation: orientation)
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    format.opaque = true
    let upright = UIGraphicsImageRenderer(size: turned.size, format: format).image { _ in turned.draw(at: .zero) }
    guard let bytes = upright.jpegData(compressionQuality: 0.9) else { return (image, data) }
    return (upright, bytes)
  }
}

/// Turns each frame before the Metal view, so that its aspect fill crops the upright picture.
private final class RotatedRenderer: NSObject, RTCVideoRenderer {
  private let target: RTCVideoRenderer
  private let degrees: Int

  init(target: RTCVideoRenderer, degrees: Int) {
    self.target = target
    self.degrees = degrees
  }

  // WebRTC reports the size with the stream's own rotation. Add ours.
  func setSize(_ size: CGSize) {
    target.setSize(degrees % 180 == 0 ? size : CGSize(width: size.height, height: size.width))
  }

  func renderFrame(_ frame: RTCVideoFrame?) {
    guard let frame,
          let rotation = RTCVideoRotation(rawValue: (frame.rotation.rawValue + degrees) % 360) else {
      target.renderFrame(frame)
      return
    }
    let turned = RTCVideoFrame(buffer: frame.buffer, rotation: rotation, timeStampNs: frame.timeStampNs)
    turned.timeStamp = frame.timeStamp
    target.renderFrame(turned)
  }
}

/// Samples the full track independently of the Metal renderer. Never queue stale frames.
private final class MotionSink: NSObject, RTCVideoRenderer {
  private let available = DispatchSemaphore(value: 1)
  private var nextSample: Int64 = 0
  private var tracker = MotionTracker()
  var onFocus: (@MainActor (MotionSink, CGPoint) -> Void)?
  private let extraRotation: Int

  init(extraRotation: Int) {
    self.extraRotation = extraRotation
  }

  func setSize(_ size: CGSize) {}

  func renderFrame(_ frame: RTCVideoFrame?) {
    guard let frame, available.wait(timeout: .now()) == .success else { return }
    let ms = Int64(DispatchTime.now().uptimeNanoseconds / 1_000_000)
    guard ms >= nextSample else {
      available.signal()
      return
    }
    nextSample = ms + 190
    DispatchQueue.global(qos: .userInitiated).async { [self] in
      defer { available.signal() }
      sample(frame, ms: ms)
      let point = CGPoint(x: CGFloat(tracker.x), y: CGFloat(tracker.y))
      DispatchQueue.main.async { [self] in onFocus?(self, point) }
    }
  }

  private func sample(_ frame: RTCVideoFrame, ms: Int64) {
    // Detect in the upright picture that the user sees.
    let rotation = Int32((frame.rotation.rawValue + extraRotation) % 360)
    if let buffer = frame.buffer as? RTCCVPixelBuffer, CVPixelBufferIsPlanar(buffer.pixelBuffer) {
      // Read only luma on hardware-decoded frames, respecting any decoder crop.
      let pixels = buffer.pixelBuffer
      guard CVPixelBufferLockBaseAddress(pixels, .readOnly) == kCVReturnSuccess else { return }
      defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
      guard let base = CVPixelBufferGetBaseAddressOfPlane(pixels, 0),
            buffer.cropX >= 0, buffer.cropY >= 0, buffer.cropWidth > 0, buffer.cropHeight > 0,
            Int(buffer.cropX) + Int(buffer.cropWidth) <= CVPixelBufferGetWidthOfPlane(pixels, 0),
            Int(buffer.cropY) + Int(buffer.cropHeight) <= CVPixelBufferGetHeightOfPlane(pixels, 0)
      else { return }
      let stride = CVPixelBufferGetBytesPerRowOfPlane(pixels, 0)
      let offset = Int(buffer.cropY) * stride + Int(buffer.cropX)
      motionSample(&tracker, base.advanced(by: offset).assumingMemoryBound(to: UInt8.self),
                   Int32(stride), buffer.cropWidth, buffer.cropHeight, rotation, ms)
    } else {
      let buffer = frame.buffer.toI420()
      withExtendedLifetime(buffer) {
        motionSample(&tracker, buffer.dataY, buffer.strideY, buffer.width, buffer.height, rotation, ms)
      }
    }
  }
}

@MainActor
final class CameraCallViewController: UIViewController, RTCVideoViewDelegate {
  private let call: CameraCall
  private let toggleMuteAction: () -> Void
  private let endCall: () -> Void
  private var video: RTCMTLVideoView?
  private let snapshot = UIImageView()
  private let statusLabel = UILabel()
  private let statusDot = UIView()
  private let muteButton = CallControl(symbol: "mic.fill", title: "Mute", color: UIColor(white: 1, alpha: 0.22))
  private let retryButton = UIButton(type: .system)
  private let actionRow = UIStackView()
  private lazy var actions = call.actions
  private lazy var moreButton = ActionShortcut(image: UIImage(systemName: "ellipsis"), title: "More")
  private var shortcutWidth: CGFloat = 0
  private var pendingActions = Set<String>()
  private let actionMessage = UILabel()
  private var actionMessageTask: Task<Void, Never>?
  private let topShade = GradientView(colors: [UIColor(white: 0, alpha: 0.7), .clear])
  private let bottomShade = GradientView(colors: [.clear, UIColor(white: 0, alpha: 0.75)])
  private var track: RTCVideoTrack?
  /// The previous session's view. It stays on screen until the new one draws.
  private var staleVideo: RTCMTLVideoView?
  private var renderer: RotatedRenderer?
  private var motion: MotionSink?
  private var videoSize = CGSize.zero
  private var focus = CGPoint(x: 0.5, y: 0.5)
  private var pan = MotionPan()
  private var panViewport = CGSize.zero
  private var displayLink: CADisplayLink?
  private var lastFrame: CFTimeInterval = 0
  private var fillsScreen = true
  private var live = false

  init(call: CameraCall, toggleMute: @escaping () -> Void, endCall: @escaping () -> Void) {
    self.call = call
    self.toggleMuteAction = toggleMute
    self.endCall = endCall
    super.init(nibName: nil, bundle: nil)
    modalPresentationStyle = .fullScreen
  }

  required init?(coder: NSCoder) { nil }

  override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .black
    snapshot.clipsToBounds = true
    applyContentMode()
    for child in [snapshot, topShade, bottomShade] {
      view.addSubview(child)
      child.translatesAutoresizingMaskIntoConstraints = false
    }
    pin(snapshot, to: view)
    view.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(toggleContentMode)))

    let title = UILabel()
    title.text = call.bell.name
    title.font = UIFontMetrics(forTextStyle: .title1).scaledFont(for: .systemFont(ofSize: 28, weight: .semibold))
    title.adjustsFontForContentSizeCategory = true
    title.textColor = .white
    title.textAlignment = .center
    title.numberOfLines = 2

    statusLabel.font = .preferredFont(forTextStyle: .subheadline)
    statusLabel.adjustsFontForContentSizeCategory = true
    statusLabel.textColor = UIColor(white: 1, alpha: 0.92)
    statusLabel.numberOfLines = 2
    statusDot.layer.cornerRadius = 4
    statusDot.translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([
      statusDot.widthAnchor.constraint(equalToConstant: 8),
      statusDot.heightAnchor.constraint(equalToConstant: 8),
    ])
    let statusRow = UIStackView(arrangedSubviews: [statusDot, statusLabel])
    statusRow.spacing = 8
    statusRow.alignment = .center
    let chip = UIView()
    chip.backgroundColor = UIColor(white: 0.06, alpha: 0.55)
    chip.layer.cornerRadius = 15
    chip.layer.cornerCurve = .continuous
    chip.addSubview(statusRow)
    statusRow.translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([
      statusRow.leadingAnchor.constraint(equalTo: chip.leadingAnchor, constant: 14),
      statusRow.trailingAnchor.constraint(equalTo: chip.trailingAnchor, constant: -14),
      statusRow.topAnchor.constraint(equalTo: chip.topAnchor, constant: 6),
      statusRow.bottomAnchor.constraint(equalTo: chip.bottomAnchor, constant: -6),
    ])
    var retryStyle = UIButton.Configuration.filled()
    retryStyle.title = "Retry"
    retryButton.configuration = retryStyle
    retryButton.addAction(UIAction { [weak self] _ in self?.call.retry() }, for: .touchUpInside)
    let header = UIStackView(arrangedSubviews: [title, chip, retryButton])
    header.axis = .vertical
    header.alignment = .center
    header.spacing = 10

    muteButton.addAction(UIAction { [weak self] _ in
      guard let self else { return }
      if self.call.showsTalk { self.call.startTalk() } else { self.toggleMuteAction() }
    }, for: .touchUpInside)
    call.talkDidFail = { [weak self] in self?.showActionMessage("Could not start talk") }
    let endButton = CallControl(symbol: "phone.down.fill", title: "End", color: .systemRed)
    endButton.addAction(UIAction { [weak self] _ in self?.endCall() }, for: .touchUpInside)
    let buttons = UIStackView(arrangedSubviews: [muteButton, endButton])
    buttons.spacing = 56
    buttons.alignment = .top

    actionRow.spacing = 8
    moreButton.showsMenuAsPrimaryAction = true
    moreButton.setContentCompressionResistancePriority(.required, for: .horizontal)
    actionMessage.font = .preferredFont(forTextStyle: .footnote)
    actionMessage.adjustsFontForContentSizeCategory = true
    actionMessage.textColor = .white
    actionMessage.textAlignment = .center
    actionMessage.numberOfLines = 3
    actionMessage.isHidden = true

    for child in [header, actionRow, buttons, actionMessage] {
      view.addSubview(child)
      child.translatesAutoresizingMaskIntoConstraints = false
    }
    let guide = view.safeAreaLayoutGuide
    NSLayoutConstraint.activate([
      header.topAnchor.constraint(equalTo: guide.topAnchor, constant: 16),
      header.leadingAnchor.constraint(greaterThanOrEqualTo: guide.leadingAnchor, constant: 20),
      header.trailingAnchor.constraint(lessThanOrEqualTo: guide.trailingAnchor, constant: -20),
      header.centerXAnchor.constraint(equalTo: guide.centerXAnchor),
      buttons.bottomAnchor.constraint(equalTo: guide.bottomAnchor, constant: -24),
      buttons.centerXAnchor.constraint(equalTo: guide.centerXAnchor),
      actionRow.leadingAnchor.constraint(greaterThanOrEqualTo: guide.leadingAnchor, constant: 20),
      actionRow.trailingAnchor.constraint(lessThanOrEqualTo: guide.trailingAnchor, constant: -20),
      actionRow.centerXAnchor.constraint(equalTo: guide.centerXAnchor),
      actionRow.bottomAnchor.constraint(equalTo: buttons.topAnchor, constant: actions.isEmpty ? 0 : -20),
      actionRow.heightAnchor.constraint(equalToConstant: actions.isEmpty ? 0 : 48),
      actionMessage.leadingAnchor.constraint(equalTo: guide.leadingAnchor, constant: 20),
      actionMessage.trailingAnchor.constraint(equalTo: guide.trailingAnchor, constant: -20),
      actionMessage.bottomAnchor.constraint(equalTo: actionRow.topAnchor, constant: -8),
      topShade.topAnchor.constraint(equalTo: view.topAnchor),
      topShade.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      topShade.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      topShade.bottomAnchor.constraint(equalTo: header.bottomAnchor, constant: 40),
      bottomShade.topAnchor.constraint(equalTo: actionRow.topAnchor, constant: -56),
      bottomShade.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      bottomShade.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      bottomShade.bottomAnchor.constraint(equalTo: view.bottomAnchor),
    ])
    call.didChange = { [weak self] in self?.update() }
    update()
  }

  private static let mdiFont: UIFont? = {
    guard let url = Bundle.main.privateFrameworksURL?
      .appendingPathComponent("App.framework/flutter_assets/assets/fonts/materialdesignicons-webfont.ttf"),
          let provider = CGDataProvider(url: url as CFURL), let font = CGFont(provider) else { return nil }
    return CTFontCreateWithGraphicsFont(font, 20, nil, nil) as UIFont
  }()

  static func actionImage(for action: HAAction, override: String?) -> UIImage? {
    if override == nil, let glyph = action.mdiGlyph, let font = mdiFont {
      let size = CGSize(width: 20, height: 20)
      return UIGraphicsImageRenderer(size: size).image { _ in
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: UIColor.white]
        let text = glyph as NSString
        let bounds = text.size(withAttributes: attributes)
        text.draw(at: CGPoint(x: (size.width - bounds.width) / 2, y: (size.height - bounds.height) / 2),
                  withAttributes: attributes)
      }.withRenderingMode(.alwaysTemplate)
    }
    return UIImage(systemName: symbol(for: action, override: override))
  }

  private static func symbol(for action: HAAction, override: String?) -> String {
    switch override {
    case "lock_open": return "lock.open.fill"
    case "lock": return "lock.fill"
    case "key": return "key.fill"
    case "door": return "door.left.hand.open"
    case "garage": return "car.fill"
    case "gate": return "arrow.up.to.line"
    case "light": return "lightbulb.fill"
    case "power": return "power"
    case "play": return "play.fill"
    case "touch": return "hand.tap.fill"
    case "bell": return "bell.fill"
    case "home": return "house.fill"
    default: break
    }
    return switch action.domain {
    case "lock": "lock.open.fill"
    case "cover": "arrow.up.to.line"
    case "light": "lightbulb.fill"
    case "switch", "automation": "power"
    case "script": "play.fill"
    default: "hand.tap.fill"
    }
  }

  private func showActionMessage(_ text: String) {
    actionMessage.text = text
    actionMessage.isHidden = false
    actionMessageTask?.cancel()
    actionMessageTask = Task { @MainActor [weak self] in
      try? await Task.sleep(nanoseconds: 5_000_000_000)
      guard !Task.isCancelled else { return }
      self?.actionMessage.isHidden = true
    }
  }

  private func layoutShortcuts() {
    let width = view.safeAreaLayoutGuide.layoutFrame.width - 40
    guard let first = actions.first, width > 0, width != shortcutWidth else { return }
    shortcutWidth = width
    actionRow.arrangedSubviews.forEach { $0.removeFromSuperview() }

    func shortcut(_ action: HAAction) -> UIButton {
      let button = ActionShortcut(image: Self.actionImage(for: action, override: call.iconKey(for: action)), title: action.name)
      button.addAction(UIAction { [weak self] _ in self?.run(action) }, for: .touchUpInside)
      return button
    }
    let primary = shortcut(first)
    actionRow.addArrangedSubview(primary)
    if actions.count == 2 {
      let second = shortcut(actions[1])
      let needed = primary.intrinsicContentSize.width + actionRow.spacing + second.intrinsicContentSize.width
      actionRow.addArrangedSubview(needed <= width ? second : moreButton)
    } else if actions.count > 2 {
      actionRow.addArrangedSubview(moreButton)
    }
    updateShortcuts()
  }

  private func updateShortcuts() {
    for (action, view) in zip(actions, actionRow.arrangedSubviews) {
      guard let button = view as? UIButton, button !== moreButton else { continue }
      let pending = pendingActions.contains(action.entityId)
      button.isEnabled = !pending
      button.configuration?.showsActivityIndicator = pending
    }
    guard moreButton.superview != nil else { return }
    moreButton.menu = UIMenu(children: actions.dropFirst().map { action in
      let pending = pendingActions.contains(action.entityId)
      return UIAction(title: pending ? "\(action.name) · Sending…" : action.name,
                      image: Self.actionImage(for: action, override: call.iconKey(for: action)),
                      attributes: pending ? .disabled : []) { [weak self] _ in self?.run(action) }
    })
  }

  private func run(_ action: HAAction) {
    guard pendingActions.insert(action.entityId).inserted else { return }
    updateShortcuts()
    showActionMessage("\(action.name) · Sending…")
    Task { @MainActor [weak self] in
      guard let self else { return }
      do {
        try await call.run(action)
        showActionMessage("\(action.name) · Done ✓")
      } catch {
        showActionMessage("\(action.name): \(error.localizedDescription)")
      }
      pendingActions.remove(action.entityId)
      updateShortcuts()
    }
  }

  private func removeStaleVideo() {
    staleVideo?.removeFromSuperview()
    staleVideo = nil
  }

  func detach() {
    removeStaleVideo()
    detachTrack()
  }

  private func detachTrack() {
    stopMotion()
    snapshot.layer.removeAllAnimations()
    snapshot.alpha = 1
    videoSize = .zero
    if let renderer { track?.remove(renderer) }
    renderer = nil
    video?.removeFromSuperview()
    track = nil
    video = nil
  }

  private func pin(_ child: UIView, to parent: UIView) {
    NSLayoutConstraint.activate([
      child.leadingAnchor.constraint(equalTo: parent.leadingAnchor),
      child.trailingAnchor.constraint(equalTo: parent.trailingAnchor),
      child.topAnchor.constraint(equalTo: parent.topAnchor),
      child.bottomAnchor.constraint(equalTo: parent.bottomAnchor),
    ])
  }

  @objc private func toggleContentMode() {
    fillsScreen.toggle()
    updateMotion()
    UIView.animate(withDuration: 0.2) { self.applyContentMode() }
  }

  private func stopMotion() {
    displayLink?.invalidate()
    displayLink = nil
    pan = MotionPan()
    panViewport = .zero
    if let motion { track?.remove(motion) }
    motion = nil
    focus = CGPoint(x: 0.5, y: 0.5)
  }

  private func updateMotion() {
    stopMotion()
    guard fillsScreen, let track, videoSize != .zero,
          UserDefaults.standard.bool(forKey: "followMotion") else { return }
    let sink = MotionSink(extraRotation: CameraRotation.degrees)
    sink.onFocus = { [weak self] source, point in
      guard let self, self.motion === source, point != self.focus else { return }
      self.focus = point
      if self.displayLink == nil {
        let link = CADisplayLink(target: self, selector: #selector(self.advancePan(_:)))
        self.displayLink = link
        self.lastFrame = CACurrentMediaTime()
        link.add(to: .main, forMode: .common)
      }
    }
    motion = sink
    track.add(sink)
  }

  override func viewDidLayoutSubviews() {
    super.viewDidLayoutSubviews()
    layoutShortcuts()
    positionVideo()
  }

  private func targetOffset(_ size: CGSize) -> (Float, Float) {
    guard size.width > 0, size.height > 0 else { return (0, 0) }
    let dx = max(0, (size.width - view.bounds.width) / (2 * size.width))
    let dy = max(0, (size.height - view.bounds.height) / (2 * size.height))
    return (Float(max(-dx, min(dx, 0.5 - focus.x))), Float(max(-dy, min(dy, 0.5 - focus.y))))
  }

  @objc private func advancePan(_ link: CADisplayLink) {
    guard let video else { return }
    let size = video.bounds.size
    let (x, y) = targetOffset(size)
    let dt = max(0, link.targetTimestamp - lastFrame)
    lastFrame = link.targetTimestamp
    if !motionPanStep(&pan, x, y, Float(dt)) {
      link.invalidate()
      displayLink = nil
    }
    video.center = CGPoint(x: view.bounds.midX + CGFloat(pan.x) * size.width,
                           y: view.bounds.midY + CGFloat(pan.y) * size.height)
  }

  private func positionVideo() {
    let bounds = view.bounds
    guard motion != nil else {
      video?.frame = bounds
      return
    }
    let scale = max(bounds.width / videoSize.width, bounds.height / videoSize.height)
    let width = max(bounds.width, videoSize.width * scale)
    let height = max(bounds.height, videoSize.height * scale)
    let size = CGSize(width: width, height: height)
    guard panViewport != bounds.size || video?.bounds.size != size else { return }
    panViewport = bounds.size
    let (x, y) = targetOffset(size)
    pan = MotionPan(x: x, y: y, vx: 0, vy: 0)
    video?.frame = CGRect(x: bounds.midX - width / 2 + CGFloat(x) * width,
                          y: bounds.midY - height / 2 + CGFloat(y) * height,
                          width: width, height: height)
  }

  private func applyContentMode() {
    video?.videoContentMode = fillsScreen ? .scaleAspectFill : .scaleAspectFit
    snapshot.contentMode = fillsScreen ? .scaleAspectFill : .scaleAspectFit
    positionVideo()
  }

  private func update() {
    statusLabel.text = call.status
    live = call.status == "Live"
    statusDot.backgroundColor = live ? .systemGreen : .systemOrange
    retryButton.isHidden = !call.canRetry
    if call.showsTalk {
      muteButton.isHidden = false
      muteButton.update(symbol: "mic.fill", title: call.talkPending ? "Connecting…" : "Talk")
    } else {
      muteButton.isHidden = !call.canMute
      muteButton.update(symbol: call.muted ? "mic.slash.fill" : "mic.fill",
                        title: call.muted ? "Unmute" : "Mute")
    }
    if !call.keepsPicture { removeStaleVideo() }
    if track !== call.video {
      if call.keepsPicture, videoSize != .zero, let previous = video {
        removeStaleVideo()
        staleVideo = previous
        video = nil
      }
      detachTrack()
      snapshot.isHidden = staleVideo != nil
      if let track = call.video {
        // A new renderer reports its first video size even when the retry keeps the old resolution.
        let video = RTCMTLVideoView()
        self.video = video
        self.track = track
        video.delegate = self
        view.insertSubview(video, belowSubview: staleVideo ?? snapshot)
        applyContentMode()
        let renderer = RotatedRenderer(target: video, degrees: CameraRotation.degrees)
        self.renderer = renderer
        track.add(renderer)
      }
    }
    snapshot.image = snapshot.isHidden ? nil : call.snapshot
  }

  nonisolated func videoView(_ videoView: RTCVideoRenderer, didChangeVideoSize size: CGSize) {
    guard size.width > 0, size.height > 0 else { return }
    Task { @MainActor [weak self] in
      guard let self, let video = self.video, video === videoView else { return }
      let firstSize = self.videoSize == .zero
      self.videoSize = size
      self.updateMotion()
      self.positionVideo()
      guard firstSize else { return }
      self.call.renderedFirstFrame()
      if let stale = self.staleVideo {
        self.staleVideo = nil
        // Like the snapshot below, wait for Metal's first draw.
        UIView.animate(withDuration: 0.12, delay: 1.0 / 30, options: [.allowUserInteraction]) {
          stale.alpha = 0
        } completion: { _ in
          stale.removeFromSuperview()
        }
      }
      guard self.snapshot.image != nil else {
        self.snapshot.isHidden = true
        return
      }
      // The size callback can precede Metal's first draw. Keep the still over
      // the initial layout, then blend it away without blocking playback.
      UIView.animate(withDuration: 0.12, delay: 1.0 / 30, options: [.allowUserInteraction]) {
        self.snapshot.alpha = 0
      } completion: { [weak self, weak video] finished in
        guard finished, let self, let video, self.video === video else { return }
        self.snapshot.isHidden = true
        self.snapshot.image = nil
        self.snapshot.alpha = 1
      }
    }
  }
}

private final class ActionShortcut: UIButton {
  init(image: UIImage?, title: String) {
    super.init(frame: .zero)
    var style = UIButton.Configuration.filled()
    style.cornerStyle = .capsule
    style.baseBackgroundColor = UIColor(white: 0.11, alpha: 0.85)
    style.baseForegroundColor = .white
    style.background.strokeColor = UIColor(white: 1, alpha: 0.28)
    style.background.strokeWidth = 1
    style.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16)
    style.image = image
    style.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(pointSize: 16, weight: .medium)
    style.imagePadding = 8
    style.title = title
    style.titleLineBreakMode = .byTruncatingTail
    style.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
      var result = attributes
      result.font = .preferredFont(forTextStyle: .subheadline)
      return result
    }
    configuration = style
    accessibilityLabel = title
  }

  required init?(coder: NSCoder) { nil }

  override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
    !(gestureRecognizer is UITapGestureRecognizer && gestureRecognizer.view !== self)
  }
}

/// A round call-screen button with a caption, matching the system call UI.
private final class CallControl: UIControl {
  private let circle = UIView()
  private let icon = UIImageView()
  private let caption = UILabel()

  init(symbol: String, title: String, color: UIColor) {
    super.init(frame: .zero)
    circle.backgroundColor = color
    circle.layer.cornerRadius = 36
    circle.isUserInteractionEnabled = false
    icon.tintColor = .white
    icon.contentMode = .center
    icon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 26, weight: .semibold)
    caption.font = .preferredFont(forTextStyle: .footnote)
    caption.textColor = .white
    caption.textAlignment = .center
    for child in [circle, icon, caption] {
      addSubview(child)
      child.translatesAutoresizingMaskIntoConstraints = false
    }
    NSLayoutConstraint.activate([
      circle.widthAnchor.constraint(equalToConstant: 72),
      circle.heightAnchor.constraint(equalToConstant: 72),
      circle.topAnchor.constraint(equalTo: topAnchor),
      circle.centerXAnchor.constraint(equalTo: centerXAnchor),
      circle.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor),
      icon.centerXAnchor.constraint(equalTo: circle.centerXAnchor),
      icon.centerYAnchor.constraint(equalTo: circle.centerYAnchor),
      caption.topAnchor.constraint(equalTo: circle.bottomAnchor, constant: 8),
      caption.leadingAnchor.constraint(equalTo: leadingAnchor),
      caption.trailingAnchor.constraint(equalTo: trailingAnchor),
      caption.bottomAnchor.constraint(equalTo: bottomAnchor),
    ])
    isAccessibilityElement = true
    accessibilityTraits = .button
    update(symbol: symbol, title: title)
  }

  required init?(coder: NSCoder) { nil }

  func update(symbol: String, title: String) {
    icon.image = UIImage(systemName: symbol)
    caption.text = title
    accessibilityLabel = title
  }

  override var isHighlighted: Bool {
    didSet { circle.alpha = isHighlighted ? 0.7 : 1 }
  }

  // Keep the parent's tap-to-toggle-fill gesture from swallowing button taps.
  override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
    !(gestureRecognizer is UITapGestureRecognizer && gestureRecognizer.view !== self)
  }
}

private final class GradientView: UIView {
  override class var layerClass: AnyClass { CAGradientLayer.self }

  init(colors: [UIColor]) {
    super.init(frame: .zero)
    isUserInteractionEnabled = false
    (layer as? CAGradientLayer)?.colors = colors.map(\.cgColor)
  }

  required init?(coder: NSCoder) { nil }
}
