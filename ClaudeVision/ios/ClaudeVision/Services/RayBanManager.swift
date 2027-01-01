import Foundation
import Combine
import UIKit
import MWDATCore
import MWDATCamera

private final class PreviewGate: @unchecked Sendable {
    private let lock = NSLock()
    private var busy = false

    func tryAcquire() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if busy { return false }
        busy = true
        return true
    }

    func release() {
        lock.lock()
        busy = false
        lock.unlock()
    }
}

@MainActor
class RayBanManager: NSObject, ObservableObject, FrameSource {

    // MARK: - FrameSource Protocol

    @Published var latestFrame: Data?
    @Published var latestImage: UIImage?
    @Published private(set) var isRunning: Bool = false
    @Published private(set) var connectionStatus: FrameSourceStatus = .disconnected
    @Published var frameCount: Int = 0

    let sourceType: FrameSourceType = .rayBan

    // MARK: - State

    @Published var glassesName: String = "Not Connected"
    @Published var hasActiveDevice: Bool = false
    @Published var registrationState: String = "unregistered"
    @Published var isRegistered: Bool = false
    @Published var isRecording: Bool = false
    var videoConfig: ClaudeConfig = ClaudeConfig()

    // Video Enhancement & Recording
    private nonisolated let enhancer = VideoEnhancer()
    private nonisolated let recorder = VideoRecorder()
    private nonisolated let previewQueue = DispatchQueue(label: "com.jeet.previewgpu", qos: .userInitiated)
    private nonisolated let previewGate = PreviewGate()
    private var pendingPhotoCompletion: ((Result<URL, Error>) -> Void)?

    // DAT SDK (v1.2.0)
    private var deviceSession: DeviceSession?
    private var camera: Camera?
    private var stream: MWDATCamera.Stream?
    private var deviceSelector: AutoDeviceSelector?
    private var sessionStateToken: AnyListenerToken?
    private var sessionErrorToken: AnyListenerToken?
    private var stateToken: AnyListenerToken?
    private var frameToken: AnyListenerToken?
    private var photoToken: AnyListenerToken?
    private var errorToken: AnyListenerToken?
    private var deviceMonitorTask: Task<Void, Never>?
    private var registrationTask: Task<Void, Never>?
    private var lastRawImage: UIImage?

    private var frameInterval: TimeInterval = 1.0
    private var jpegQuality: CGFloat = 0.5
    private var lastCaptureTime: Date = .distantPast

    // MARK: - Configuration

    func configure(frameInterval: TimeInterval = 1.0, jpegQuality: CGFloat = 0.5) {
        self.frameInterval = frameInterval
        self.jpegQuality = jpegQuality
    }

    // MARK: - Registration (MUST complete before streaming)

    func startMonitoringRegistration() {
        let wearables = Wearables.shared
        registrationTask = Task { @MainActor in
            for await state in wearables.registrationStateStream() {
                switch state {
                case .registered:
                    self.registrationState = "registered"
                    self.isRegistered = true
                    print("[RayBan] Registration complete")
                case .registering:
                    self.registrationState = "registering"
                    print("[RayBan] Registration in progress...")
                case .available, .unavailable:
                    self.registrationState = "unregistered"
                    self.isRegistered = false
                    print("[RayBan] Not registered")
                @unknown default:
                    break
                }
            }
        }

        // Check current state
        let currentState = wearables.registrationState
        switch currentState {
        case .registered:
            isRegistered = true
            registrationState = "registered"
        case .registering:
            registrationState = "registering"
        case .available, .unavailable:
            registrationState = "unregistered"
        @unknown default:
            break
        }
    }

    func register() async {
        guard !isRegistered else {
            print("[RayBan] Already registered")
            return
        }

        do {
            print("[RayBan] Starting registration with Meta AI...")
            connectionStatus = .connecting
            try await Wearables.shared.startRegistration()
        } catch {
            print("[RayBan] Registration error: \(error)")
            connectionStatus = .error("Registration failed: \(error.localizedDescription)")
        }
    }

    // MARK: - FrameSource Implementation

    func start() throws {
        guard !isRunning else { return }

        // Re-check registration state directly from SDK
        let currentState = Wearables.shared.registrationState
        if currentState == .registered {
            isRegistered = true
            registrationState = "registered"
        }

        guard isRegistered else {
            print("[RayBan] Not registered (state: \(currentState)) — starting registration first")
            connectionStatus = .error("Tap 'Connect Glasses' in Settings to register with Meta AI first")
            Task { await register() }
            return
        }

        connectionStatus = .connecting
        print("[RayBan] Starting stream session...")

        let wearables = Wearables.shared
        let selector = AutoDeviceSelector(wearables: wearables)
        self.deviceSelector = selector

        // Monitor device availability and auto-attach session when glasses are ready
        deviceMonitorTask = Task { @MainActor in
            for await device in selector.activeDeviceStream() {
                self.hasActiveDevice = device != nil
                if device != nil {
                    self.glassesName = "Ray-Ban Meta"
                    print("[RayBan] Device active")
                    if self.stream == nil {
                        self.startSessionAndStream(wearables: wearables, selector: selector)
                    }
                } else {
                    self.glassesName = "Put on glasses / open hinges"
                    print("[RayBan] No active device yet")
                }
            }
        }

        // Also attempt immediate session start if device is already ready
        startSessionAndStream(wearables: wearables, selector: selector)
    }

    private func startSessionAndStream(wearables: any WearablesInterface, selector: AutoDeviceSelector) {
        guard self.deviceSession == nil else { return }

        do {
            let deviceSession = try wearables.createSession(deviceSelector: selector)
            self.deviceSession = deviceSession

            sessionStateToken = deviceSession.statePublisher.listen { [weak self] (sessState: DeviceSessionState) in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    print("[RayBan] DeviceSession state: \(sessState)")
                    switch sessState {
                    case .started:
                        self.attachCameraAndStartStream(deviceSession: deviceSession)
                    case .stopped:
                        self.stream?.stop()
                        self.camera?.stop()
                        self.stream = nil
                        self.camera = nil
                        self.isRunning = false
                        self.connectionStatus = .disconnected
                    case .idle, .starting, .paused, .stopping:
                        self.connectionStatus = .connecting
                    @unknown default:
                        break
                    }
                }
            }

            sessionErrorToken = deviceSession.errorPublisher.listen { [weak self] (sessErr: DeviceSessionError) in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    print("[RayBan] DeviceSession error: \(sessErr)")
                    if case .noEligibleDevice = sessErr {
                        self.connectionStatus = .connecting
                        self.glassesName = "Waiting for glasses (open hinges / wear them)"
                    } else if case .deviceNotWorn = sessErr {
                        self.connectionStatus = .error("Put on your Ray-Ban Meta glasses to stream")
                    } else {
                        self.connectionStatus = .error(sessErr.description)
                    }
                }
            }

            try deviceSession.start()
            if deviceSession.state == .started {
                attachCameraAndStartStream(deviceSession: deviceSession)
            }
        } catch let err as DeviceSessionError {
            self.sessionStateToken = nil
            self.sessionErrorToken = nil
            self.deviceSession = nil
            self.camera = nil
            self.stream = nil
            switch err {
            case .noEligibleDevice:
                connectionStatus = .connecting
                glassesName = "Waiting for glasses (open hinges / wear them)"
            case .deviceNotWorn:
                connectionStatus = .error("Put on your Ray-Ban Meta glasses to stream")
            default:
                connectionStatus = .error(err.description)
            }
            return
        } catch {
            self.sessionStateToken = nil
            self.sessionErrorToken = nil
            self.deviceSession = nil
            self.camera = nil
            self.stream = nil
            connectionStatus = .error(error.localizedDescription)
            return
        }
    }

    private func attachCameraAndStartStream(deviceSession: DeviceSession) {
        guard self.stream == nil else { return }

        let session: MWDATCamera.Stream
        do {
            let config = StreamConfiguration(
                videoCodec: .raw,
                resolution: .high,
                frameRate: 24
            )
            guard let camera = try deviceSession.addCamera(config: config) else {
                connectionStatus = .error("Could not attach camera on glasses")
                return
            }
            self.camera = camera
            session = camera.stream
            self.stream = session
        } catch let err as DeviceSessionError {
            connectionStatus = .error(err.description)
            return
        } catch {
            connectionStatus = .error(error.localizedDescription)
            return
        }

        // State changes
        stateToken = session.statePublisher.listen { [weak self] (state: StreamState) in
            Task { @MainActor [weak self] in
                guard let self else { return }
                print("[RayBan] State: \(state)")
                switch state {
                case .streaming:
                    self.isRunning = true
                    self.connectionStatus = .connected
                case .stopped:
                    self.isRunning = false
                    self.connectionStatus = .disconnected
                case .waitingForDevice:
                    self.connectionStatus = .connecting
                case .starting:
                    self.connectionStatus = .connecting
                case .stopping:
                    self.connectionStatus = .connecting
                case .paused:
                    self.connectionStatus = .connecting
                @unknown default:
                    break
                }
            }
        }

        // Video frames (decode & enhance off MainActor so stream starts fast and never lags)
        frameToken = session.videoFramePublisher.listen { [weak self] (videoFrame: VideoFrame) in
            guard let self else { return }
            guard let rawImage = videoFrame.makeUIImage() else { return }
            guard self.previewGate.tryAcquire() else { return }

            let enhancer = self.enhancer
            let recorder = self.recorder
            let gate = self.previewGate
            let queue = self.previewQueue

            Task { @MainActor [weak self] in
                guard let self else {
                    gate.release()
                    return
                }
                self.lastRawImage = rawImage
                let cfg = self.videoConfig
                let isRec = self.isRecording
                let interval = self.frameInterval
                let quality = self.jpegQuality

                queue.async { [weak self] in
                    defer { gate.release() }

                    if isRec {
                        recorder.append(image: rawImage, enhancer: enhancer, config: cfg)
                    }

                    let needsProcessing = cfg.deGrainPreset != .off || cfg.shootOrientation != .fullWide || cfg.stabilizationMode != .off
                    let uiImage = needsProcessing ? enhancer.enhanceForPreview(rawImage, config: cfg) : rawImage

                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        self.latestImage = uiImage
                        self.frameCount += 1

                        let now = Date()
                        if now.timeIntervalSince(self.lastCaptureTime) >= interval {
                            self.lastCaptureTime = now
                            if let jpegData = uiImage.jpegData(compressionQuality: quality) {
                                self.latestFrame = jpegData
                            }
                        }
                    }
                }
            }
        }

        // High-res photo capture listener
        photoToken = session.photoDataPublisher.listen { [weak self] (photoData: PhotoData) in
            Task { @MainActor [weak self] in
                guard let self, let completion = self.pendingPhotoCompletion else { return }
                self.pendingPhotoCompletion = nil
                if let img = UIImage(data: photoData.data) {
                    let enhanced = self.enhancer.enhanceForPreview(img, config: self.videoConfig)
                    MediaStorageManager.shared.savePhoto(enhanced, completion: completion)
                } else {
                    completion(.failure(NSError(domain: "RayBanManager", code: -2, userInfo: [NSLocalizedDescriptionKey: "Invalid photo data from glasses"])))
                }
            }
        }

        // Errors
        errorToken = session.errorPublisher.listen { [weak self] (error: StreamError) in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let msg = self.formatError(error)
                print("[RayBan] Error: \(msg)")
                self.connectionStatus = .error(msg)
            }
        }

        // Request camera permission THEN start (matches VisionClaw pattern)
        Task {
            do {
                let wearables = Wearables.shared
                print("[RayBan] Checking camera permission...")
                let status = try await wearables.checkPermissionStatus(.camera)
                print("[RayBan] Camera permission status: \(status)")
                if status == .granted {
                    print("[RayBan] Camera permission already granted — starting session")
                    session.start()
                    print("[RayBan] Session start() called, state: \(session.state)")
                    return
                }

                print("[RayBan] Requesting camera permission (will open Meta AI)...")
                let result = try await wearables.requestPermission(.camera)
                print("[RayBan] Permission result: \(result)")
                if result == .granted {
                    print("[RayBan] Camera permission granted — starting session")
                    session.start()
                    print("[RayBan] Session start() called, state: \(session.state)")
                } else {
                    print("[RayBan] Camera permission denied by user")
                    self.connectionStatus = .error("Camera permission denied. Grant in Meta AI app.")
                }
            } catch {
                print("[RayBan] Permission error: \(error)")
                // Try starting anyway — Developer Mode may bypass permissions
                print("[RayBan] Attempting session start despite permission error...")
                session.start()
                print("[RayBan] Fallback session start() called, state: \(session.state)")
            }
        }
    }

    func stop() {
        stream?.stop()
        camera?.stop()
        deviceSession?.stop()
        sessionStateToken = nil
        sessionErrorToken = nil
        stateToken = nil
        frameToken = nil
        photoToken = nil
        errorToken = nil
        pendingPhotoCompletion = nil
        deviceMonitorTask?.cancel()
        deviceMonitorTask = nil
        stream = nil
        camera = nil
        deviceSession = nil
        deviceSelector = nil
        lastRawImage = nil
        isRunning = false
        connectionStatus = .disconnected
        latestFrame = nil
        latestImage = nil
        glassesName = "Not Connected"
        hasActiveDevice = false
    }

    func startRecording() throws {
        guard !isRecording else { return }
        enhancer.resetStabilizer()
        try recorder.start(config: videoConfig)
        isRecording = true
    }

    func stopRecording(completion: @escaping (Result<Void, Error>) -> Void) {
        guard isRecording else { return }
        isRecording = false
        recorder.stopAndSave(completion: completion)
    }

    func captureEnhancedPhoto(completion: @escaping (Result<URL, Error>) -> Void) {
        if let stream, stream.state == .streaming {
            pendingPhotoCompletion = completion
            let initiated = stream.capturePhoto(format: .jpeg)
            if initiated {
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
                    guard let self, let fallback = self.pendingPhotoCompletion else { return }
                    self.pendingPhotoCompletion = nil
                    if let source = self.lastRawImage ?? self.latestImage {
                        let enhanced = self.enhancer.enhanceForPreview(source, config: self.videoConfig)
                        MediaStorageManager.shared.savePhoto(enhanced, completion: fallback)
                    } else {
                        fallback(.failure(NSError(domain: "RayBanManager", code: -1, userInfo: [NSLocalizedDescriptionKey: "Photo capture timed out"])))
                    }
                }
                return
            }
            pendingPhotoCompletion = nil
        }

        guard let source = lastRawImage ?? latestImage else {
            completion(.failure(NSError(domain: "RayBanManager", code: -1, userInfo: [NSLocalizedDescriptionKey: "No glasses frame available yet"])))
            return
        }
        let enhanced = enhancer.enhanceForPreview(source, config: videoConfig)
        MediaStorageManager.shared.savePhoto(enhanced, completion: completion)
    }

    func consumeFrame() -> Data? {
        return latestFrame
    }

    func cleanup() {
        stop()
        registrationTask?.cancel()
        registrationTask = nil
    }

    // MARK: - Error Formatting

    private func formatError(_ error: StreamError) -> String {
        switch error {
        case .deviceNotFound: return "Glasses not found. Power on and open hinges."
        case .deviceNotConnected: return "Glasses disconnected. Check Bluetooth."
        case .permissionDenied: return "Camera permission denied. Grant in Meta AI app Settings."
        case .hingesClosed: return "Open the glasses hinges to stream."
        case .thermalHot: return "Glasses overheating. Streaming paused."
        case .batteryLow: return "Glasses battery too low."
        case .timeout: return "Connection timed out. Try again."
        case .videoStreamingError: return "Video stream failed. Restart app."
        case .audioStreamingError: return "Audio stream failed."
        case .internalError: return "Internal SDK error. Restart app."
        @unknown default: return "Glasses stream error."
        }
    }
}
