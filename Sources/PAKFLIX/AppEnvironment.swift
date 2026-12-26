import Foundation

/// Build-time only. No preference or server response can change the route.
enum PlaybackDeliveryBuild {
    static var secure: Bool {
#if PAKFLIX_SECURE_MEDIA_GATEWAY
        true
#else
        false
#endif
    }
    static var diagnostic: String { secure ? "secure-gateway" : "existing-development-route" }
}



/// Compile-time variant prevents launch flags or preferences from redirecting QA
/// into the preview's storage. Tests resolve either variant against fixture roots.
struct AppEnvironment: Sendable {
    enum Variant: String, Sendable { case production, qa, gatewayTest }
#if PAKFLIX_GATEWAY_REPAIR_TEST
    static let gatewayBundleID = "com.pakflix.mac.gatewayrepairtest"
    static let gatewayName = "PAKFLIX Gateway Repair Test"
    static let gatewayNamespace = "PAKFLIX-GatewayRepairTest"
#else
    static let gatewayBundleID = "com.pakflix.mac.gatewaytest"
    static let gatewayName = "PAKFLIX Gateway Test"
    static let gatewayNamespace = "PAKFLIX-GatewayTest"
#endif
    static let releaseBundleID = "com.pakflix.mac"
#if PAKFLIX_UPDATE_QA
    static let qaBundleID = "com.pakflix.mac.updateqa"
    static let qaNamespace = "PAKFLIX-UpdateQA"
#else
    static let qaBundleID = "com.pakflix.mac.qa"
    static let qaNamespace = "PAKFLIX-QA"
#endif
    static let previewBundleID = "com.pakflix.phase25.refresh.preview"
    static var compiledVariant: Variant {
#if PAKFLIX_GATEWAY_TEST
        return .gatewayTest
#elseif PAKFLIX_QA
        return .qa
#else
        return .production
#endif
    }
    static var executableArchitecture: String {
#if arch(arm64)
        return "arm64"
#elseif arch(x86_64)
        return "x86_64"
#else
        return "unknown"
#endif
    }
    static let current = AppEnvironment(variant: compiledVariant, bundleID: Bundle.main.bundleIdentifier ?? previewBundleID)
    let variant: Variant
    let bundleID: String
    let home: URL
    let caches: URL
    let temporary: URL
    init(variant: Variant, bundleID: String, home: URL = FileManager.default.homeDirectoryForCurrentUser,
         caches: URL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0],
         temporary: URL = FileManager.default.temporaryDirectory) {
        self.variant = variant; self.bundleID = bundleID; self.home = home; self.caches = caches; self.temporary = temporary
    }
    var isGatewayTest: Bool { variant == .gatewayTest }
    var isIsolated: Bool { isQA || isGatewayTest }
    private var isPublicRelease: Bool { variant == .production && bundleID == Self.releaseBundleID }
    var isQA: Bool { variant == .qa }
    var displayName: String {
        if isGatewayTest { return Self.gatewayName }
        if isQA { return Bundle.main.infoDictionary?["CFBundleDisplayName"] as? String ?? "PAKFLIX QA" }
        return "PAKFLIX"
    }
    var defaultsDomain: String { isGatewayTest ? Self.gatewayBundleID + ".preferences.v1" : (isQA ? Self.qaBundleID + ".preferences.v1" : bundleID) }
    var keychainService: String { isGatewayTest ? Self.gatewayBundleID + ".credentials.v1" : (isQA ? Self.qaBundleID + ".credentials.v1" : (isPublicRelease ? Self.releaseBundleID + ".credentials.v1" : "com.pakflix.native.credentials.v1")) }
    var keychainAccount: String { "jellyfin" }
    var applicationSupport: URL { home.appendingPathComponent("Library/Application Support/" + (isGatewayTest ? Self.gatewayNamespace : (isQA ? Self.qaNamespace : (isPublicRelease ? "PAKFLIX-Mac" : "PAKFLIX-Native"))), isDirectory: true) }
    var journalURL: URL { applicationSupport.appendingPathComponent("AuthState/v1/state.json") }
    var legacyURL: URL? { (isIsolated || isPublicRelease) ? nil : home.appendingPathComponent("Library/Application Support/PAKFLIX/session.json") }
    var cacheRoot: URL {
        if isPublicRelease { return caches.appendingPathComponent("PAKFLIX-Mac", isDirectory: true) }
        return caches.appendingPathComponent(isGatewayTest ? Self.gatewayNamespace : (isQA ? Self.qaNamespace : "PAKFLIX"), isDirectory: true)
    }
    var metadataRoot: URL { cacheRoot.appendingPathComponent("Metadata", isDirectory: true) }
    var artworkRoot: URL { cacheRoot.appendingPathComponent("Artwork", isDirectory: true) }
    var subtitleRoot: URL {
        if isPublicRelease { return temporary.appendingPathComponent("PAKFLIX-Mac-Subtitles-v2", isDirectory: true) }
        return temporary.appendingPathComponent(isGatewayTest ? Self.gatewayNamespace + "-Subtitles-v2" : (isQA ? Self.qaNamespace + "-Subtitles-v2" : "PAKFLIX-Subtitles-v2"), isDirectory: true)
    }
    var logsRoot: URL { home.appendingPathComponent("Library/Logs/" + (isGatewayTest ? Self.gatewayNamespace : (isQA ? Self.qaNamespace : (isPublicRelease ? "PAKFLIX-Mac" : "PAKFLIX-Native"))), isDirectory: true) }
    var legacyAudioDefaultsDomain: String? { (isIsolated || isPublicRelease) ? nil : "com.pakflix.phase25.workspace.preview" }
    var preferences: UserDefaults {
        // No silent fallback to standard defaults if a QA suite cannot initialize.
        if isIsolated { return UserDefaults(suiteName: defaultsDomain)! }
        return .standard
    }
    func audioPreference(defaults: UserDefaults? = nil, legacyDefaults: (String) -> UserDefaults? = { UserDefaults(suiteName: $0) }) -> String {
        if let value = (defaults ?? preferences).string(forKey: "audioOutput") { return value }
        if let domain = legacyAudioDefaultsDomain, let value = legacyDefaults(domain)?.string(forKey: "audioOutput") { return value }
        return "Automatic"
    }
    func persistence(operations: KeychainOperations = SystemKeychainOperations()) -> SessionPersisting {
        SessionPersistence(credentials: KeychainCredentialStore(operations: operations, service: keychainService, account: keychainAccount),
                           journal: FileSessionJournal(url: journalURL), legacy: {
            guard let source = legacyURL else { return nil }
            return try LegacySessionFile.read(source)
        })
    }
    /// Invoked before any model, cache or credential store is created.
    func validateLaunch(info: [String: Any]) throws {
        if isGatewayTest {
            guard PlaybackDeliveryBuild.secure, bundleID == Self.gatewayBundleID,
                  info["PAKFLIXVariant"] as? String == "gatewayTest", info["PAKFLIXSecureGateway"] as? Bool == true,
                  info["CFBundleExecutable"] as? String == "PAKFLIXGatewayTest" else { throw EnvironmentFailure.identityMismatch }
        } else if bundleID == Self.gatewayBundleID || info["PAKFLIXVariant"] as? String == "gatewayTest" || info["PAKFLIXSecureGateway"] as? Bool == true {
            throw EnvironmentFailure.identityMismatch
        } else if isQA {
            guard bundleID == Self.qaBundleID, info["PAKFLIXVariant"] as? String == "qa",
                  info["CFBundleExecutable"] as? String == "PAKFLIXQA" else { throw EnvironmentFailure.identityMismatch }
        } else if bundleID == Self.qaBundleID || info["PAKFLIXVariant"] as? String == "qa" {
            throw EnvironmentFailure.identityMismatch
        }
    }
    func recordQADiagnostics(info: [String: Any]) throws {
        guard isIsolated else { return }
        let record = ["variant": variant.rawValue, "bundleIdentifier": bundleID,
                      "version": info["CFBundleShortVersionString"] as? String ?? "unknown",
                      "build": info["CFBundleVersion"] as? String ?? "unknown",
                      "applicationSupport": applicationSupport.path, "journal": journalURL.path,
                      "keychainService": keychainService, "defaultsDomain": defaultsDomain,
                      "metadata": metadataRoot.path, "artwork": artworkRoot.path, "subtitles": subtitleRoot.path,
                      "legacyImport": "disabled", "dependencies": "development Homebrew libmpv (not self-contained)",
                      "architecture": Self.executableArchitecture, "mediaRoute": PlaybackDeliveryBuild.diagnostic]
        try FileManager.default.createDirectory(at: logsRoot, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let file = logsRoot.appendingPathComponent("environment.json")
        try JSONSerialization.data(withJSONObject: record, options: [.prettyPrinted, .sortedKeys]).write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }
}
enum EnvironmentFailure: LocalizedError {
    case identityMismatch
    var errorDescription: String? { "The application build variant and bundle identity do not match. Rebuild PAKFLIX QA using Scripts/build-qa.sh. No session storage was opened." }
}
