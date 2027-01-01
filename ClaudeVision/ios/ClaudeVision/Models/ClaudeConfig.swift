import Foundation

enum AIProvider: String, Codable, CaseIterable, Identifiable {
    case anthropic = "anthropic"
    case openai = "openai"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .anthropic: return "Claude (Anthropic)"
        case .openai: return "ChatGPT (OpenAI)"
        }
    }
}

enum ShootOrientation: String, Codable, CaseIterable, Identifiable {
    case fullWide = "full_wide"
    case portrait = "portrait"
    case landscape = "landscape"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .fullWide: return "Full Wide (No Crop)"
        case .portrait: return "Portrait (9:16)"
        case .landscape: return "Landscape (16:9)"
        }
    }
}

enum VideoResolutionPreset: String, Codable, CaseIterable, Identifiable {
    case native = "native"
    case uhd3k = "3k"
    case uhd4k = "4k"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .native: return "Native (720p)"
        case .uhd3k: return "3K Cinema"
        case .uhd4k: return "4K Ultra"
        }
    }

    func dimensions(for orientation: ShootOrientation) -> (width: Int, height: Int) {
        switch (self, orientation) {
        case (.native, .fullWide), (.native, .portrait): return (720, 1280)
        case (.native, .landscape): return (1280, 720)
        case (.uhd3k, .fullWide), (.uhd3k, .portrait): return (1620, 2880)
        case (.uhd3k, .landscape): return (2880, 1620)
        case (.uhd4k, .fullWide), (.uhd4k, .portrait): return (2160, 3840)
        case (.uhd4k, .landscape): return (3840, 2160)
        }
    }
}

enum StabilizationMode: String, Codable, CaseIterable, Identifiable {
    case off = "off"
    case standard = "standard"
    case cinema = "cinema"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .off: return "Off"
        case .standard: return "Standard"
        case .cinema: return "Cinema Smooth"
        }
    }
}

enum DeGrainPreset: String, Codable, CaseIterable, Identifiable {
    case off = "off"
    case natural = "natural"
    case nightDeGrain = "night"
    case proClean = "pro"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .off: return "Off"
        case .natural: return "Natural"
        case .nightDeGrain: return "Night De-Grain"
        case .proClean: return "Pro Clean (Max)"
        }
    }
}

struct ClaudeConfig: Codable {
    var gatewayHost: String = "46.247.108.191"
    var gatewayPort: Int = 30023
    var videoFrameInterval: TimeInterval = 1.0
    var videoJPEGQuality: Double = 0.85
    var speechPauseThreshold: TimeInterval = 1.5
    var elevenLabsAPIKey: String = ""
    var elevenLabsVoiceId: String = "21m00Tcm4TlvDq8ikWAM" // Rachel (default)
    var channelToken: String = ""
    var aiProvider: AIProvider = .anthropic
    var aiModel: String = ""
    var shootOrientation: ShootOrientation = .portrait
    var videoResolution: VideoResolutionPreset = .uhd4k
    var stabilizationMode: StabilizationMode = .standard
    var deGrainPreset: DeGrainPreset = .nightDeGrain
    var deGrainStrength: Double = 0.65
    var sharpnessBoost: Double = 0.55
    var lowLightBoost: Double = 0.25

    init() {}

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedHost = try container.decodeIfPresent(String.self, forKey: .gatewayHost) ?? "46.247.108.191"
        let decodedPort = try container.decodeIfPresent(Int.self, forKey: .gatewayPort) ?? 30023
        if decodedHost.isEmpty || decodedHost == "MR-DULA-SOLUTIONS.local" || decodedHost == "192.168.1.3" {
            gatewayHost = "46.247.108.191"
            gatewayPort = 30023
        } else {
            gatewayHost = decodedHost
            gatewayPort = decodedPort
        }
        videoFrameInterval = try container.decodeIfPresent(TimeInterval.self, forKey: .videoFrameInterval) ?? 1.0
        videoJPEGQuality = try container.decodeIfPresent(Double.self, forKey: .videoJPEGQuality) ?? 0.85
        speechPauseThreshold = try container.decodeIfPresent(TimeInterval.self, forKey: .speechPauseThreshold) ?? 1.5
        elevenLabsAPIKey = try container.decodeIfPresent(String.self, forKey: .elevenLabsAPIKey) ?? ""
        elevenLabsVoiceId = try container.decodeIfPresent(String.self, forKey: .elevenLabsVoiceId) ?? "21m00Tcm4TlvDq8ikWAM"
        channelToken = try container.decodeIfPresent(String.self, forKey: .channelToken) ?? ""
        aiProvider = try container.decodeIfPresent(AIProvider.self, forKey: .aiProvider) ?? .anthropic
        aiModel = try container.decodeIfPresent(String.self, forKey: .aiModel) ?? ""
        shootOrientation = try container.decodeIfPresent(ShootOrientation.self, forKey: .shootOrientation) ?? .portrait
        videoResolution = try container.decodeIfPresent(VideoResolutionPreset.self, forKey: .videoResolution) ?? .uhd4k
        stabilizationMode = try container.decodeIfPresent(StabilizationMode.self, forKey: .stabilizationMode) ?? .standard
        deGrainPreset = try container.decodeIfPresent(DeGrainPreset.self, forKey: .deGrainPreset) ?? .nightDeGrain
        deGrainStrength = try container.decodeIfPresent(Double.self, forKey: .deGrainStrength) ?? 0.65
        sharpnessBoost = try container.decodeIfPresent(Double.self, forKey: .sharpnessBoost) ?? 0.55
        lowLightBoost = try container.decodeIfPresent(Double.self, forKey: .lowLightBoost) ?? 0.25
    }

    var baseURL: URL {
        URL(string: "http://\(gatewayHost):\(gatewayPort)")!
    }

    var wsURL: URL {
        var comps = URLComponents()
        comps.scheme = "ws"
        comps.host = gatewayHost
        comps.port = gatewayPort
        comps.path = "/ws"
        if !channelToken.isEmpty {
            comps.queryItems = [URLQueryItem(name: "token", value: channelToken)]
        }
        return comps.url!
    }

    var chatURL: URL { baseURL.appendingPathComponent("chat") }
    var healthURL: URL { baseURL.appendingPathComponent("health") }
    var toolsURL: URL { baseURL.appendingPathComponent("tools") }

    // MARK: - Persistence

    private static let storageKey = "ClaudeConfig"

    func save() {
        if let data = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(data, forKey: Self.storageKey)
        }
    }

    static func load() -> ClaudeConfig {
        guard let data = UserDefaults.standard.data(forKey: storageKey),
              let config = try? JSONDecoder().decode(ClaudeConfig.self, from: data) else {
            return ClaudeConfig()
        }
        return config
    }
}
