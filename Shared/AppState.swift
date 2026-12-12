import Foundation
import Security

private enum LoginFlowError: Error, LocalizedError {
    case missingPrefsResponse
    case localAPI(String)

    var errorDescription: String? {
        switch self {
        case .missingPrefsResponse:
            return "Control server preferences were not returned by LocalAPI"
        case .localAPI(let message):
            return message
        }
    }
}

private let appInstallMarkerKey = "top.yesican.awgscale.install-marker.v3"
private let vpnPermissionEnabledKey = "top.yesican.awgscale.vpn-permission-enabled.v1"
private let packetTunnelProviderEntitlementKey = "com.apple.developer.networking.networkextension"
let officialControlServerURL = "https://controlplane.tailscale.com"
let systemVPNUnavailableMessage = "This install was not signed with the Network Extension entitlement. AwgScale will use app-only mode."

/// Normalize a user-entered Headscale/control-plane URL.
///
/// Control URLs are server origins (optionally with a path), so credentials,
/// queries, and fragments are rejected instead of being forwarded to the Go
/// backend. HTTP remains supported for local/self-hosted development servers.
func normalizedCustomControlServerURL(_ value: String) -> String? {
    let trimmedValue = value.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmedValue.isEmpty else { return nil }

    let valueWithScheme = trimmedValue.contains("://")
        ? trimmedValue
        : "https://\(trimmedValue)"
    guard valueWithScheme.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
          var components = URLComponents(string: valueWithScheme),
          let scheme = components.scheme?.lowercased(),
          scheme == "http" || scheme == "https",
          let host = components.host,
          !host.isEmpty,
          components.user == nil,
          components.password == nil,
          components.query == nil,
          components.fragment == nil else {
        return nil
    }

    components.scheme = scheme
    return components.url?.absoluteString
}

/// Resolve the control plane for a login request. A missing or blank custom
/// value always means the official Tailscale control plane; it must not inherit
/// a previously selected Headscale server from persisted backend preferences.
func resolvedLoginControlServerURL(_ requestedValue: String?) -> String? {
    guard let requestedValue,
          !requestedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        return officialControlServerURL
    }
    return normalizedCustomControlServerURL(requestedValue)
}

private func isOfficialControlServerURL(_ value: String) -> Bool {
    guard let components = URLComponents(string: value),
          components.scheme?.lowercased() == "https",
          let host = components.host?.lowercased() else {
        return false
    }
    let path = components.percentEncodedPath
    return (host == "controlplane.tailscale.com" || host == "login.tailscale.com")
        && (path.isEmpty || path == "/")
        && components.user == nil
        && components.password == nil
        && components.query == nil
        && components.fragment == nil
}

/// Validate the initial BrowseToURL emitted by the active login backend.
///
/// Official login URLs mirror the Go backend's HTTPS `tailscale.com` boundary.
/// The active-attempt ID prevents a delayed Headscale notification from opening
/// during a later official login. Custom control planes may hand authentication
/// off to an IdP, so only the safe web schemes are required for those flows.
func isAuthenticationURLAllowed(_ value: String, controlServerURL: String) -> Bool {
    guard let components = URLComponents(string: value),
          let scheme = components.scheme?.lowercased(),
          scheme == "http" || scheme == "https",
          let host = components.host?.lowercased(),
          !host.isEmpty,
          components.user == nil,
          components.password == nil else {
        return false
    }

    if isOfficialControlServerURL(controlServerURL) {
        return scheme == "https"
            && (host == "tailscale.com" || host.hasSuffix(".tailscale.com"))
    }

    if scheme == "https" {
        return true
    }
    return URLComponents(string: controlServerURL)?.scheme?.lowercased() == "http"
}

func defaultVPNPermissionEnabled(
    hasVPNCapability: Bool = hasPacketTunnelProviderEntitlement(),
    stored: Bool? = UserDefaults.standard.object(forKey: vpnPermissionEnabledKey) as? Bool
) -> Bool {
    guard hasVPNCapability else { return false }
    if let stored {
        return stored
    }
    return true
}

func hasPacketTunnelProviderEntitlement() -> Bool {
    if entitlementAllowsPacketTunnelProvider(runtimeNetworkExtensionEntitlement()) {
        return true
    }

    guard let entitlements = embeddedProvisioningProfileEntitlements() else {
        return false
    }
    return entitlementAllowsPacketTunnelProvider(entitlements[packetTunnelProviderEntitlementKey])
}

func entitlementAllowsPacketTunnelProvider(_ entitlement: Any?) -> Bool {
    if let values = entitlement as? [Any] {
        return values.contains { ($0 as? String) == "packet-tunnel-provider" }
    }

    return (entitlement as? Bool) == true
}

private func runtimeNetworkExtensionEntitlement() -> Any? {
    typealias SecTaskCreateFromSelfFunc = @convention(c) (CFAllocator?) -> Unmanaged<AnyObject>?
    typealias SecTaskCopyValueFunc = @convention(c) (OpaquePointer, CFString, UnsafeMutablePointer<Unmanaged<CFError>?>?) -> Unmanaged<CFTypeRef>?

    guard let handle = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_LAZY) else { return nil }
    defer { dlclose(handle) }

    guard let createSym = dlsym(handle, "SecTaskCreateFromSelf"),
          let copySym = dlsym(handle, "SecTaskCopyValueForEntitlement") else { return nil }

    let createFunc = unsafeBitCast(createSym, to: SecTaskCreateFromSelfFunc.self)
    let copyFunc = unsafeBitCast(copySym, to: SecTaskCopyValueFunc.self)

    // SecTaskCreateFromSelf follows the Create Rule (+1); release() balances the ownership.
    guard let task = createFunc(nil) else { return nil }
    defer { task.release() }

    // SecTaskCopyValueForEntitlement follows the Copy Rule (+1); takeRetainedValue() balances it.
    return copyFunc(OpaquePointer(task.toOpaque()), packetTunnelProviderEntitlementKey as CFString, nil)?.takeRetainedValue()
}

private func embeddedProvisioningProfileEntitlements() -> [String: Any]? {
    guard let profileURL = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
          let profileData = try? Data(contentsOf: profileURL),
          let plistData = embeddedProvisioningProfilePlistData(from: profileData),
          let profile = try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil) as? [String: Any] else {
        return nil
    }
    return profile["Entitlements"] as? [String: Any]
}

private func embeddedProvisioningProfilePlistData(from data: Data) -> Data? {
    let startMarker = Data("<?xml".utf8)
    let endMarker = Data("</plist>".utf8)
    guard let startRange = data.range(of: startMarker),
          let endRange = data.range(of: endMarker, options: [], in: startRange.lowerBound..<data.endIndex) else {
        return nil
    }
    return Data(data[startRange.lowerBound..<endRange.upperBound])
}

private extension IpnState {
    init?(backendState: String) {
        switch backendState {
        case "NoState": self = .noState
        case "NeedsLogin": self = .needsLogin
        case "NeedsMachineAuth": self = .needsMachineAuth
        case "Stopped": self = .stopped
        case "Starting": self = .starting
        case "Running": self = .running
        default: return nil
        }
    }

}

func awgRefreshNeedsFollowUp(
    force: Bool,
    activePeerFingerprint: Set<String>,
    currentPeerFingerprint: Set<String>
) -> Bool {
    force || activePeerFingerprint != currentPeerFingerprint
}

func awgOperationStartBlockReason(
    isAnyAwgOperationInProgress: Bool,
    isBackendTransitionInProgress: Bool
) -> String? {
    if isAnyAwgOperationInProgress {
        return "Another AWG operation is already in progress"
    }
    if isBackendTransitionInProgress {
        return "Network backend is busy"
    }
    return nil
}

struct AwgOperationCoordinator {
    private(set) var generation: UInt64 = 0
    private(set) var hasPendingRefresh = false

    mutating func begin() -> UInt64 {
        generation &+= 1
        return generation
    }

    mutating func invalidate() {
        generation &+= 1
        hasPendingRefresh = false
    }

    mutating func queueRefresh() {
        hasPendingRefresh = true
    }

    func isCurrent(_ candidate: UInt64) -> Bool {
        candidate == generation
    }

    mutating func finish(_ candidate: UInt64) -> Bool? {
        guard isCurrent(candidate) else { return nil }
        let shouldRefresh = hasPendingRefresh
        hasPendingRefresh = false
        // End the epoch as well as the busy state. Standalone prefs reads that
        // began during this operation must not become valid merely because the
        // operation completed before their older response arrived.
        generation &+= 1
        return shouldRefresh
    }
}

/// App-wide state container driven by ipn.Notify events.
///
/// In the dual-process architecture:
/// - Extension receives Notify from Go backend → writes to App Group UserDefaults
/// - Extension posts Darwin notification ("state changed")
/// - App's AppState observes Darwin notification → reads from App Group UserDefaults
///
/// This replaces single-process global state with app/extension IPC state.
/// All updates must happen on @MainActor since SwiftUI observes this.
struct InAppTerminalPresentationRequest: Identifiable {
    let id = UUID()
    let initialHost: String
    let initialPort: Int
    let sshHint: String?
    let autoConnectInitialHost: Bool
}

@MainActor
class AppState: ObservableObject {
    // MARK: - Published State

    @Published var ipnState: IpnState = .noState
    @Published var currentProfile: LoginProfile?
    @Published var prefs: IpnPrefs?
    @Published var selfNode: PeerNode?
    @Published var peers: [PeerNode] = []
    @Published var health: HealthState?
    @Published var lastError: String?
    @Published var isLoggingIn: Bool = false
    @Published private(set) var isLoggingOut: Bool = false
    @Published private(set) var canUseVPNPermission: Bool
    @Published var usesVPNPermission: Bool
    @Published var isSwitchingNetworkMode: Bool = false
    @Published var isRestoringSession: Bool = false
    @Published var isAwaitingMachineAuth: Bool = false
    @Published var browseToURL: String?
    @Published var pendingWantRunning: Bool?
    @Published var isUpdatingExitNode: Bool = false
    @Published var pendingExitNodeID: String?
    @Published var pendingExitNodeAllowLANAccess: Bool?
    @Published var isInAppExitNodePickerPresented: Bool = false
    @Published var isInAppBrowserPresented: Bool = false
    @Published var inAppTerminalPresentation: InAppTerminalPresentationRequest?
    @Published var outgoingTaildropFiles: [TaildropOutgoingFile] = []
    @Published var incomingTaildropFiles: [TaildropIncomingFile] = []
    @Published var taildropFilesWaiting: Bool = false
    @Published var taildropInboxRevision: Int = 0
    @Published var taildropPromptedInboxRevision: Int = 0
    @Published var latestTaildropFileName: String?

    // MARK: - AWG State

    /// Per-peer AWG config status: normalizedHostname → hasAwgConfig
    @Published var awgPeersStatus: [String: Bool] = [:]
    /// Per-peer AWG config data: normalizedHostname → AwgPeerResult
    @Published var awgPeersData: [String: AwgPeerResult] = [:]
    /// Whether the local machine has non-default AWG config
    @Published var localAwgStatus: Bool = false
    /// Local AWG config from prefs, if present.
    @Published var currentAwgConfig: AmneziaWGPrefs?
    /// Toast-style status message for AWG operations
    @Published var awgStatusMessage: String?
    @Published var isAwgStatusRefreshing = false
    /// Hostname of peer currently being synced (nil if no sync in progress)
    @Published var awgSyncInProgress: String?
    @Published private(set) var isAwgOperationInProgress = false
    var isAnyAwgOperationInProgress: Bool {
        isAwgOperationInProgress || isAwgStatusRefreshing
    }

    // MARK: - Packet transport (QUIC / native+AWG)

    /// Running data-plane mode reported by the backend ("native", "http3-ip",
    /// "quic-ip"). Reflects the engine that is actually running.
    @Published var transportActiveMode: String = "native"
    /// Staged data-plane mode that becomes active after the next restart.
    @Published var transportDesiredMode: String = "native"
    /// Whether a staged transport change is waiting for a restart to activate.
    @Published var transportPendingRestart: Bool = false
    /// Whether this backend exposes a managed packet-transport profile. QUIC
    /// selection is only offered when true.
    @Published var transportAvailable: Bool = false
    @Published var showQuicConfirmation = false
    @Published private(set) var transportError: String?

    /// Single UI switch state. It must reflect the mode the engine is *actually*
    /// running (active), never a staged-but-not-yet-running desired mode, so a
    /// failed or still-pending switch can never appear as success.
    var isQuicTransportEnabled: Bool {
        TransportControlStatus.quicModes.contains(transportActiveMode)
    }

    /// True when a staged transport change has not yet been confirmed running.
    /// The UI must surface this as an unfinished/failed switch, not success.
    var isTransportRestartPending: Bool {
        transportPendingRestart || transportActiveMode != transportDesiredMode
    }
    /// Whether AWG peers have been loaded (prevent duplicate requests)
    private var awgPeersLoaded = false
    private var awgPeersLoading = false
    private var awgRefreshPending = false
    private var awgActiveRefreshPeerFingerprint: Set<String> = []
    private var awgRefreshTask: Task<Void, Never>?
    private var awgRefreshGeneration: UInt64 = 0
    private var awgOperationCoordinator = AwgOperationCoordinator()
    private var localAwgReadGeneration: UInt64 = 0
    private var awgLastRefresh: Date?
    private var awgLastRefreshPeerFingerprint: Set<String> = []
    private let awgRefreshInterval: TimeInterval = 30
    private var notificationSyncTask: Task<Void, Never>?
    private var notificationSyncGeneration: UInt64 = 0

    /// Reference to VPNManager for IPC. Set by the app at launch.
    weak var vpnManager: VPNManager?
    private let loginBackend: AppLoginBackend
    private var isCompletingAppLogin = false
    private var loginStartTask: Task<Void, Never>?
    private var loginCompletionTask: Task<Void, Never>?
    private var logoutTask: Task<Void, Never>?
    private var loginCompletionPollTask: Task<Void, Never>?
    private var activeLoginAttemptID: UUID?
    private var activeLoginControlServerURL: String?
    private var loginMachineAuthPending = false
    private var loginBrowserWasPresented = false
    private var profileBackendLeaseCount = 0
    private var profileStartedTemporaryBackend = false
    private var profileBackendStartTask: Task<Void, Error>?
    private var isResumingAppBackend = false

    var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0.1"
    }

    var tailscaleAwgVersion: String {
        GoBridge.coreVersion
    }

    var taildropPromptMessage: String {
        if let latestTaildropFileName, !latestTaildropFileName.isEmpty {
            return "Received \(latestTaildropFileName). Open Taildrop to view or share it."
        }
        return "A file was received over Taildrop. Open Taildrop to view or share it."
    }

    var vpnPermissionModeDescription: String {
        if !canUseVPNPermission {
            return systemVPNUnavailableMessage
        }
        return usesVPNPermission
            ? "System-wide VPN mode keeps the original behavior. Switching modes resets the current app/VPN network session but keeps the login."
            : "App-only mode keeps tailnet traffic inside AwgScale. Switching modes resets the current app/VPN network session but keeps the login."
    }

    var hasVisibleSession: Bool {
        currentProfile != nil || selfNode != nil || !peers.isEmpty || pendingWantRunning != nil || awgSyncInProgress != nil || isAwgOperationInProgress || isUpdatingExitNode || isSwitchingNetworkMode || isRestoringSession
    }

    var shouldShowLoginView: Bool {
        !hasVisibleSession && (ipnState == .noState || ipnState == .needsLogin || ipnState == .needsMachineAuth)
    }

    var effectiveExitNodeID: String? {
        pendingExitNodeID ?? prefs?.ExitNodeID
    }

    var effectiveExitNodeAllowLANAccess: Bool {
        pendingExitNodeAllowLANAccess ?? prefs?.ExitNodeAllowLANAccess ?? false
    }

    var appNetworkIsActive: Bool {
        ipnState == .running || ipnState == .starting
    }

    func effectiveVPNIsActive(systemActive: Bool) -> Bool {
        pendingWantRunning ?? (usesVPNPermission ? systemActive : appNetworkIsActive)
    }

    func presentInAppBrowser() {
        guard appNetworkIsActive else { return }
        isInAppBrowserPresented = true
    }

    func presentInAppExitNodePicker() {
        guard appNetworkIsActive else { return }
        isInAppExitNodePickerPresented = true
    }

    func dismissInAppExitNodePicker() {
        isInAppExitNodePickerPresented = false
    }

    func dismissInAppBrowser() {
        isInAppBrowserPresented = false
    }

    func presentInAppTerminal(initialHost: String = "", initialPort: Int = 22, sshHint: String? = nil, autoConnectInitialHost: Bool = false) {
        guard appNetworkIsActive else { return }
        inAppTerminalPresentation = InAppTerminalPresentationRequest(
            initialHost: initialHost,
            initialPort: initialPort,
            sshHint: sshHint,
            autoConnectInitialHost: autoConnectInitialHost
        )
    }

    func dismissInAppTerminal() {
        inAppTerminalPresentation = nil
    }

    func setUsesVPNPermission(_ enabled: Bool) {
        guard !isLoggingOut else {
            lastError = "Wait for logout to finish before changing network mode."
            return
        }
        guard usesVPNPermission != enabled else { return }
        guard !isAwgOperationInProgress else {
            lastError = "Wait for the current AWG configuration change to finish."
            return
        }
        guard profileBackendLeaseCount == 0 else {
            lastError = "Wait for profile management to finish before changing network mode."
            return
        }
        guard !enabled || canUseVPNPermission else {
            usesVPNPermission = false
            UserDefaults.standard.set(false, forKey: vpnPermissionEnabledKey)
            UserDefaults.standard.synchronize()
            persistSharedVPNPermissionMode(false)
            lastError = systemVPNUnavailableMessage
            return
        }
        guard !isBackendTransitionInProgress else {
            lastError = "Wait for the current connection change to finish."
            return
        }

        let previousMode = usesVPNPermission
        usesVPNPermission = enabled
        UserDefaults.standard.set(enabled, forKey: vpnPermissionEnabledKey)
        UserDefaults.standard.synchronize()
        persistSharedVPNPermissionMode(enabled)
        isSwitchingNetworkMode = true
        lastError = nil

        Task {
            await resetNetworksForPermissionModeChange(from: previousMode, to: enabled)
        }
    }

    private func resetNetworksForPermissionModeChange(from previousMode: Bool, to enabled: Bool) async {
        let preservedAwgConfig = currentAwgConfig ?? prefs?.AmneziaWG
        defer {
            isSwitchingNetworkMode = false
        }

        loginCompletionPollTask?.cancel()
        loginCompletionPollTask = nil
        pendingWantRunning = nil
        if !isLoggingIn && !loginMachineAuthPending {
            isAwaitingMachineAuth = false
        }

        if loginBackend.isRunning {
            do {
                try await LocalAPIClient.login(loginBackend).setWantRunning(false, timeout: 1000)
            } catch {
                NSLog("Ignoring app backend stop during mode switch: \(error)")
            }
        }
        loginBackend.stop()

        if let vpn = vpnManager {
            if vpn.isTunnelActive {
                do {
                    try await LocalAPIClient.vpn(vpn).setWantRunning(false, timeout: 1000)
                } catch {
                    NSLog("Ignoring VPN backend stop during mode switch: \(error)")
                }
                await vpn.prepareToDisconnect()
            }
            vpn.disconnect()
            do {
                try await vpn.resetAfterPermissionModeChange()
            } catch {
                usesVPNPermission = previousMode
                UserDefaults.standard.set(previousMode, forKey: vpnPermissionEnabledKey)
                persistSharedVPNPermissionMode(previousMode)
                lastError = error.localizedDescription
                return
            }
        }

        updateCachedPrefs(wantRunning: false)
        if let preservedAwgConfig {
            currentAwgConfig = preservedAwgConfig
            localAwgStatus = preservedAwgConfig.hasNonDefaultValues
        }
        if hasBackendSnapshot {
            ipnState = .stopped
            sharedDefaults?.set(IpnState.stopped.rawValue, forKey: IPCConstants.keyIPNState)
        } else if !isLoggingIn && !isAwaitingMachineAuth {
            ipnState = .needsLogin
            sharedDefaults?.set(IpnState.needsLogin.rawValue, forKey: IPCConstants.keyIPNState)
        }
        sharedDefaults?.removeObject(forKey: IPCConstants.keyLastError)
        sharedDefaults?.synchronize()
        lastError = nil

        if !enabled {
            isSwitchingNetworkMode = false
            resumeAppBackendIfNeeded(vpnActive: false, allowColdStart: hasBackendSnapshot)
        }
    }

    private var hasBackendSnapshot: Bool {
        currentProfile != nil || selfNode != nil || !peers.isEmpty
    }

    var isBackendTransitionInProgress: Bool {
        isLoggingOut || pendingWantRunning != nil || awgSyncInProgress != nil || isAwgOperationInProgress ||
            isUpdatingExitNode || isSwitchingNetworkMode || profileBackendLeaseCount > 0 ||
            isResumingAppBackend
    }

    private var isPreservingSnapshotForBackendTransition: Bool {
        hasBackendSnapshot && (pendingWantRunning == true || awgSyncInProgress != nil || isAwgOperationInProgress || isUpdatingExitNode || isSwitchingNetworkMode)
    }

    private var isAppLoginBackendExpected: Bool {
        !usesVPNPermission || isLoggingIn || isAwaitingMachineAuth ||
            loginMachineAuthPending || profileBackendLeaseCount > 0
    }

    private var shouldProtectExistingSessionFromLoginStart: Bool {
        hasBackendSnapshot || vpnManager?.isTunnelActive == true || isBackendTransitionInProgress
    }

    private var canShowMachineAuthDuringLogin: Bool {
        isLoggingIn || loginBrowserWasPresented || loginMachineAuthPending
    }

    private func showMachineAuthPending() {
        ipnState = .needsMachineAuth
        isAwaitingMachineAuth = true
        loginMachineAuthPending = true
        browseToURL = nil
    }

    // MARK: - Initialization

    init(vpnPermissionCapability: Bool = hasPacketTunnelProviderEntitlement(), loginBackend: AppLoginBackend? = nil) {
        self.loginBackend = loginBackend ?? AppLoginBackend()
        self.canUseVPNPermission = vpnPermissionCapability
        self.usesVPNPermission = defaultVPNPermissionEnabled(hasVPNCapability: vpnPermissionCapability)

        resetPersistedStateAfterFreshInstallIfNeeded()
        persistSharedVPNPermissionMode(usesVPNPermission)

        // Load initial state from App Group
        loadSharedState()

        // Observe Darwin notifications from Extension
        observeDarwinNotification(IPCConstants.notifyStateChanged) { [weak self] in
            Task { @MainActor in
                self?.loadSharedState()
            }
        }
    }

    // MARK: - Shared State Reading (from App Group UserDefaults)

    private func resetPersistedStateAfterFreshInstallIfNeeded() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: appInstallMarkerKey) else { return }

        clearSharedLoginState()
        clearPersistedGoState()
        defaults.set(true, forKey: appInstallMarkerKey)
        defaults.synchronize()
    }

    private func resetStaleLoginState() {
        invalidateActiveLoginAttempt()
        loginCompletionPollTask?.cancel()
        loginCompletionPollTask = nil
        loginBackend.stop()
        guard !shouldProtectExistingSessionFromLoginStart else { return }
        clearSharedLoginState()
        clearPersistedGoState()
        clearInMemorySessionState()
    }

    private var shouldResumeLoginBackendOnForeground: Bool {
        !usesVPNPermission && hasBackendSnapshot || isLoggingIn || isAwaitingMachineAuth ||
            loginMachineAuthPending || profileBackendLeaseCount > 0
    }

    private func clearSharedLoginState() {
        guard let defaults = sharedDefaults else { return }
        let keys = [
            IPCConstants.keyPrefsJSON,
            IPCConstants.keyNetMapJSON,
            IPCConstants.keyBrowseToURL,
            IPCConstants.keyLoginFinished,
            IPCConstants.keyHealthJSON,
            IPCConstants.keySelfNodeJSON,
            IPCConstants.keyLastError,
            IPCConstants.keyTunnelHasDefaultRoute,
            IPCConstants.keyCurrentProfileID,
            IPCConstants.keyOutgoingFilesJSON,
            IPCConstants.keyIncomingFilesJSON,
            IPCConstants.keyTaildropFilesWaiting,
            IPCConstants.keyTaildropInboxRevision,
            IPCConstants.keyTaildropPromptedInboxRevision,
            IPCConstants.keyTaildropLastFileName,
        ]
        keys.forEach { defaults.removeObject(forKey: $0) }
        defaults.set(IpnState.needsLogin.rawValue, forKey: IPCConstants.keyIPNState)
        defaults.synchronize()
        postDarwinNotification(IPCConstants.notifyStateChanged)
    }

    private func clearSharedBackendSnapshot(_ defaults: UserDefaults) {
        let keys = [
            IPCConstants.keyPrefsJSON,
            IPCConstants.keyNetMapJSON,
            IPCConstants.keyHealthJSON,
            IPCConstants.keySelfNodeJSON,
            IPCConstants.keyTunnelHasDefaultRoute,
            IPCConstants.keyCurrentProfileID,
            IPCConstants.keyOutgoingFilesJSON,
            IPCConstants.keyIncomingFilesJSON,
            IPCConstants.keyTaildropFilesWaiting,
            IPCConstants.keyTaildropInboxRevision,
            IPCConstants.keyTaildropPromptedInboxRevision,
            IPCConstants.keyTaildropLastFileName,
        ]
        keys.forEach { defaults.removeObject(forKey: $0) }
    }

    private func persistLoginBackendSnapshot(_ notify: IpnNotify) {
        guard let defaults = sharedDefaults else { return }

        let state = notify.State.flatMap(IpnState.init(rawValue:))
        let shouldClearBackendSnapshot = state?.clearsBackendSnapshot ?? false

        if let stateInt = notify.State {
            defaults.set(stateInt, forKey: IPCConstants.keyIPNState)
            if shouldClearBackendSnapshot {
                clearSharedBackendSnapshot(defaults)
            }
        }

        if !shouldClearBackendSnapshot, let prefs = notify.Prefs,
           let prefsData = try? JSONEncoder().encode(prefs) {
            defaults.set(String(data: prefsData, encoding: .utf8), forKey: IPCConstants.keyPrefsJSON)
        }

        if !shouldClearBackendSnapshot, let netMap = notify.NetMap,
           let netMapData = try? JSONEncoder().encode(netMap) {
            defaults.set(String(data: netMapData, encoding: .utf8), forKey: IPCConstants.keyNetMapJSON)
        }

        if !shouldClearBackendSnapshot, let health = notify.Health,
           let healthData = try? JSONEncoder().encode(health) {
            defaults.set(String(data: healthData, encoding: .utf8), forKey: IPCConstants.keyHealthJSON)
        }

        defaults.synchronize()
    }

    private func clearInMemorySessionState() {
        invalidateActiveLoginAttempt()
        ipnState = .needsLogin
        clearBackendSnapshotState()
        lastError = nil
        browseToURL = nil
        isLoggingIn = false
        isAwaitingMachineAuth = false
        isCompletingAppLogin = false
        loginMachineAuthPending = false
        loginBrowserWasPresented = false
        pendingWantRunning = nil
        isUpdatingExitNode = false
        pendingExitNodeID = nil
        pendingExitNodeAllowLANAccess = nil
        isInAppExitNodePickerPresented = false
        isInAppBrowserPresented = false
        inAppTerminalPresentation = nil
        outgoingTaildropFiles = []
        incomingTaildropFiles = []
        taildropFilesWaiting = false
        taildropInboxRevision = 0
        taildropPromptedInboxRevision = 0
        latestTaildropFileName = nil
        isAwgOperationInProgress = false
    }

    private func clearBackendSnapshotState() {
        invalidateAwgRefresh()
        awgOperationCoordinator.invalidate()
        localAwgReadGeneration &+= 1
        currentProfile = nil
        prefs = nil
        selfNode = nil
        peers = []
        health = nil
        awgPeersStatus = [:]
        awgPeersData = [:]
        localAwgStatus = false
        currentAwgConfig = nil
        awgStatusMessage = nil
        showQuicConfirmation = false
        transportError = nil
        awgSyncInProgress = nil
        isAwgOperationInProgress = false
        awgPeersLoaded = false
        awgLastRefresh = nil
        awgLastRefreshPeerFingerprint = []
        isUpdatingExitNode = false
        pendingExitNodeID = nil
        pendingExitNodeAllowLANAccess = nil
        synchronizeNotificationsFromCurrentState()
    }

    private func shouldClearBackendSnapshot(for state: IpnState) -> Bool {
        state.clearsBackendSnapshot && !isPreservingSnapshotForBackendTransition
    }

    private func updateCachedPrefs(
        wantRunning: Bool? = nil,
        exitNodeID: String? = nil,
        routeAll: Bool? = nil,
        exitNodeAllowLANAccess: Bool? = nil
    ) {
        prefs = IpnPrefs(
            WantRunning: wantRunning ?? prefs?.WantRunning,
            RouteAll: routeAll ?? prefs?.RouteAll,
            CorpDNS: prefs?.CorpDNS,
            AmneziaWG: prefs?.AmneziaWG,
            ExitNodeID: exitNodeID ?? prefs?.ExitNodeID,
            ExitNodeAllowLANAccess: exitNodeAllowLANAccess ?? prefs?.ExitNodeAllowLANAccess,
            ControlURL: prefs?.ControlURL,
            Hostname: prefs?.Hostname
        )
    }

    /// Read state written by the Packet Tunnel Extension.
    func loadSharedState() {
        guard let defaults = sharedDefaults else { return }

        // ipn.State
        let stateRaw = defaults.integer(forKey: IPCConstants.keyIPNState)
        var clearsBackendSnapshot = false
        if let state = IpnState(rawValue: stateRaw) {
            ipnState = state
            clearsBackendSnapshot = shouldClearBackendSnapshot(for: state)
            if clearsBackendSnapshot {
                clearBackendSnapshotState()
            }
        }

        // Prefs
        if !clearsBackendSnapshot,
           let prefsStr = defaults.string(forKey: IPCConstants.keyPrefsJSON),
           let prefsData = prefsStr.data(using: .utf8) {
            prefs = try? JSONDecoder().decode(IpnPrefs.self, from: prefsData)
            updateLocalAwgStatusFromCachedPrefs()
        }

        // NetMap
        if !clearsBackendSnapshot,
           let netMapStr = defaults.string(forKey: IPCConstants.keyNetMapJSON),
           let netMapData = netMapStr.data(using: .utf8) {
            if let netMap = try? JSONDecoder().decode(NetworkMap.self, from: netMapData) {
                updatePeers(from: netMap)
            }
        }

        // Interactive login is owned by the in-app backend. While it is active,
        // never let delayed PacketTunnel/shared-defaults state replace its URL
        // or complete the wrong login attempt.
        if isLoggingIn {
            defaults.removeObject(forKey: IPCConstants.keyBrowseToURL)
            defaults.removeObject(forKey: IPCConstants.keyLoginFinished)
        } else {
            let newBrowseURL = defaults.string(forKey: IPCConstants.keyBrowseToURL)
            if newBrowseURL != browseToURL {
                browseToURL = newBrowseURL
            }
            if newBrowseURL != nil {
                loginBrowserWasPresented = true
            }

            if defaults.bool(forKey: IPCConstants.keyLoginFinished) {
                browseToURL = nil
                defaults.removeObject(forKey: IPCConstants.keyLoginFinished)
                finishAppLogin()
            }
        }

        // Health
        if !clearsBackendSnapshot,
           let healthStr = defaults.string(forKey: IPCConstants.keyHealthJSON),
           let healthData = healthStr.data(using: .utf8) {
            if let health = try? JSONDecoder().decode(HealthState.self, from: healthData) {
                self.health = visibleHealth(from: health)
            }
        }

        if !clearsBackendSnapshot,
           let outgoingStr = defaults.string(forKey: IPCConstants.keyOutgoingFilesJSON),
           let outgoingData = outgoingStr.data(using: .utf8),
           let outgoingFiles = try? JSONDecoder().decode([TaildropOutgoingFile].self, from: outgoingData) {
            outgoingTaildropFiles = outgoingFiles
        }

        if !clearsBackendSnapshot,
           let incomingStr = defaults.string(forKey: IPCConstants.keyIncomingFilesJSON),
           let incomingData = incomingStr.data(using: .utf8),
           let incomingFiles = try? JSONDecoder().decode([TaildropIncomingFile].self, from: incomingData) {
            incomingTaildropFiles = incomingFiles
        }

        if !clearsBackendSnapshot {
            taildropFilesWaiting = defaults.bool(forKey: IPCConstants.keyTaildropFilesWaiting)
            taildropInboxRevision = defaults.integer(forKey: IPCConstants.keyTaildropInboxRevision)
            taildropPromptedInboxRevision = defaults.integer(forKey: IPCConstants.keyTaildropPromptedInboxRevision)
            latestTaildropFileName = defaults.string(forKey: IPCConstants.keyTaildropLastFileName)
        }

        // Last error
        let sharedLastError = defaults.string(forKey: IPCConstants.keyLastError)
        if shouldSuppressSharedLastError(sharedLastError) {
            lastError = nil
            defaults.removeObject(forKey: IPCConstants.keyLastError)
        } else {
            lastError = sharedLastError
        }

        synchronizeNotificationsFromCurrentState()
    }

    private func shouldSuppressSharedLastError(_ message: String?) -> Bool {
        guard let message else { return false }
        guard pendingWantRunning == false else { return false }
        return message.localizedCaseInsensitiveContains("setTunnelNetworkSettings")
    }

    // MARK: - Notify Processing (direct, for Extension-side use)

    /// Process an ipn.Notify JSON payload from Go backend.
    func handleNotify(_ data: Data) {
        do {
            let notify = try JSONDecoder().decode(IpnNotify.self, from: data)
            applyNotify(notify)
        } catch {
            lastError = "Failed to decode notification: \(error.localizedDescription)"
        }
    }

    private func applyNotify(_ notify: IpnNotify, fromLoginBackend: Bool = false) {
        var clearsBackendSnapshot = false
        if let stateInt = notify.State, let state = IpnState(rawValue: stateInt) {
            ipnState = state
            clearsBackendSnapshot = shouldClearBackendSnapshot(for: state)
            if clearsBackendSnapshot {
                clearBackendSnapshotState()
            }
            if state == .needsMachineAuth && fromLoginBackend && canShowMachineAuthDuringLogin {
                showMachineAuthPending()
                startLoginCompletionPolling()
            }
        }

        if !clearsBackendSnapshot, let prefs = notify.Prefs {
            self.prefs = prefs
            updateLocalAwgStatusFromCachedPrefs()
        }

        if !clearsBackendSnapshot, let netMap = notify.NetMap {
            updatePeers(from: netMap)
        }

        if let url = notify.BrowseToURL {
            if fromLoginBackend {
                applyLoginBackendBrowseURL(url)
            } else {
                browseToURL = url
                loginBrowserWasPresented = true
            }
        }

        if notify.LoginFinished != nil {
            isLoggingIn = false
            browseToURL = nil
            finishAppLogin()
        }

        if !clearsBackendSnapshot,
           let health = notify.Health,
           !fromLoginBackend || vpnManager?.isTunnelActive == true {
            self.health = visibleHealth(from: health)
        }

        if !clearsBackendSnapshot, let outgoingFiles = notify.OutgoingFiles {
            outgoingTaildropFiles = outgoingFiles
        }

        if !clearsBackendSnapshot, let incomingFiles = notify.IncomingFiles {
            incomingTaildropFiles = incomingFiles
        }

        if !clearsBackendSnapshot, notify.FilesWaiting != nil {
            taildropFilesWaiting = true
        }

        synchronizeNotificationsFromCurrentState()
    }

    private func applyLoginBackendBrowseURL(_ url: String) {
        guard isLoggingIn,
              activeLoginAttemptID != nil,
              let controlServerURL = activeLoginControlServerURL else {
            return
        }

        guard isAuthenticationURLAllowed(url, controlServerURL: controlServerURL) else {
            failActiveLogin(
                "The login server returned an unexpected authentication URL. "
                    + "Official sign-in only opens Tailscale authentication pages."
            )
            return
        }

        browseToURL = url
        loginBrowserWasPresented = true
    }

    private func updateLocalAwgStatusFromCachedPrefs() {
        currentAwgConfig = prefs?.AmneziaWG
        localAwgStatus = currentAwgConfig?.hasNonDefaultValues == true
    }

    func markTaildropFilesSeen() {
        taildropFilesWaiting = false
        taildropPromptedInboxRevision = max(taildropPromptedInboxRevision, taildropInboxRevision)
        sharedDefaults?.set(false, forKey: IPCConstants.keyTaildropFilesWaiting)
        sharedDefaults?.set(taildropPromptedInboxRevision, forKey: IPCConstants.keyTaildropPromptedInboxRevision)
    }

    func markTaildropPromptPresented(revision: Int) {
        guard revision > taildropPromptedInboxRevision else { return }
        taildropPromptedInboxRevision = revision
        sharedDefaults?.set(revision, forKey: IPCConstants.keyTaildropPromptedInboxRevision)
    }

    private var shouldSuppressTransientLoginStateHealthWarning: Bool {
        hasVisibleSession && (ipnState == .noState || ipnState == .starting || isBackendTransitionInProgress)
    }

    private func visibleHealth(from health: HealthState) -> HealthState {
        guard shouldSuppressTransientLoginStateHealthWarning,
              let warnings = health.Warnings,
              !warnings.isEmpty else {
            return health
        }

        let filteredWarnings = warnings.filter { code, state in
            code != "login-state" && state.WarnableCode != "login-state"
        }
        return HealthState(Warnings: filteredWarnings)
    }

    private func synchronizeNotificationsFromCurrentState() {
        notificationSyncGeneration &+= 1
        let generation = notificationSyncGeneration
        let keyExpiry = parsedTailscaleTimestamp(selfNode?.keyExpiry)
        let currentHealth = health

        notificationSyncTask?.cancel()
        notificationSyncTask = Task { [weak self] in
            guard let self,
                  !Task.isCancelled,
                  notificationSyncGeneration == generation else {
                return
            }

            await NotificationManager.shared.synchronizeState(
                keyExpiry: keyExpiry,
                health: currentHealth
            )

            guard !Task.isCancelled,
                  notificationSyncGeneration == generation else {
                return
            }
            notificationSyncTask = nil
        }
    }

    private func updatePeers(from netMap: NetworkMap) {
        var allPeers: [PeerNode] = []

        // Self node
        if let selfData = netMap.SelfNode {
            let userProfile = selfData.UserID.flatMap { uid in
                netMap.UserProfiles?[String(uid)]
            }
            let self_ = PeerNode(from: selfData, isSelf: true, userProfile: userProfile)
            selfNode = self_
            allPeers.append(self_)
        }

        // Peer nodes
        if let peerNodes = netMap.Peers {
            for peerData in peerNodes {
                let userProfile = peerData.UserID.flatMap { uid in
                    netMap.UserProfiles?[String(uid)]
                }
                allPeers.append(PeerNode(from: peerData, isSelf: false, userProfile: userProfile))
            }
        }

        peers = allPeers

    }

    private func activeLocalAPIClient() async throws -> LocalAPIClient {
        if usesVPNPermission, let vpn = vpnManager, vpn.isTunnelActive {
            return .vpn(vpn)
        }

        if isBackendTransitionInProgress {
            throw LoginFlowError.localAPI("VPN backend is restarting")
        }

        if loginBackend.isRunning {
            guard isAppLoginBackendExpected else {
                loginBackend.stop()
                throw LoginFlowError.localAPI("VPN backend is not active")
            }
            return .login(loginBackend)
        }

        guard isAppLoginBackendExpected || !hasBackendSnapshot else {
            throw LoginFlowError.localAPI("VPN backend is not active")
        }

        try await ensureAppBackendReadyForControlPlane()
        return .login(loginBackend)
    }

    func inAppBrowserProxy() async throws -> InAppBrowserProxy {
        let endpoint = "/localapi/v0/awgscale/browser-proxy"
        let client = try await activeLocalAPIClient()
        let response = try await client.raw(
            method: "GET",
            endpoint: endpoint,
            timeout: 5000
        )
        return try response.decodedBody(InAppBrowserProxy.self, endpoint: endpoint)
    }

    func openInAppSSHSession(host: String, port: Int, username: String, password: String, privateKey: String = "", passphrase: String = "") async throws -> InAppSSHResponse {
        let endpoint = "/localapi/v0/awgscale/ssh/open"
        let request = InAppSSHOpenRequest(
            host: host,
            port: port,
            username: username,
            password: password,
            privateKey: privateKey,
            passphrase: passphrase,
            terminal: "xterm-256color",
            columns: 80,
            rows: 24,
            timeoutMillis: 15000
        )
        let body = try JSONEncoder().encode(request)
        let response = try await activeLocalAPIClient().raw(
            method: "POST",
            endpoint: endpoint,
            body: body,
            timeout: 20000
        )
        return try response.decodedBody(InAppSSHResponse.self, endpoint: endpoint)
    }

    func sendInAppSSHInput(sessionID: String, input: String) async throws -> InAppSSHResponse {
        let endpoint = "/localapi/v0/awgscale/ssh/send"
        let request = InAppSSHSendRequest(sessionID: sessionID, input: input, waitMillis: 35)
        let body = try JSONEncoder().encode(request)
        let response = try await activeLocalAPIClient().raw(
            method: "POST",
            endpoint: endpoint,
            body: body,
            timeout: 5000
        )
        return try response.decodedBody(InAppSSHResponse.self, endpoint: endpoint)
    }

    func readInAppSSHSession(sessionID: String, waitMillis: Int = 100) async throws -> InAppSSHResponse {
        let endpoint = "/localapi/v0/awgscale/ssh/read"
        let request = InAppSSHSessionRequest(sessionID: sessionID, waitMillis: waitMillis)
        let body = try JSONEncoder().encode(request)
        let response = try await activeLocalAPIClient().raw(
            method: "POST",
            endpoint: endpoint,
            body: body,
            timeout: 5000
        )
        return try response.decodedBody(InAppSSHResponse.self, endpoint: endpoint)
    }

    func closeInAppSSHSession(sessionID: String) async {
        let endpoint = "/localapi/v0/awgscale/ssh/close"
        let request = InAppSSHSessionRequest(sessionID: sessionID)
        guard let body = try? JSONEncoder().encode(request) else { return }
        _ = try? await activeLocalAPIClient().raw(
            method: "POST",
            endpoint: endpoint,
            body: body,
            timeout: 5000
        )
    }

    private func ensureAppBackendReadyForControlPlane() async throws {
        if loginBackend.isRunning { return }
        guard isAppLoginBackendExpected || !hasBackendSnapshot else {
            throw LoginFlowError.localAPI("VPN backend is not active")
        }
        let tolerateStartupTransient = hasBackendSnapshot || isBackendTransitionInProgress

        try await loginBackend.start { [weak self] data in
            self?.handleLoginBackendNotify(data)
        }

        guard let backendState = await loginBackendState() else {
            if tolerateStartupTransient { return }
            loginBackend.stop()
            throw LoginFlowError.localAPI("No active backend")
        }

        ipnState = backendState
        switch backendState {
        case .needsLogin, .noState:
            if tolerateStartupTransient { return }
            loginBackend.stop()
            throw LoginFlowError.localAPI("No active backend")
        case .needsMachineAuth:
            loginBackend.stop()
            throw LoginFlowError.localAPI("Machine authorization pending")
        default:
            isAwaitingMachineAuth = false
            loginMachineAuthPending = false
            await fetchCurrentProfileFromLoginBackend()
        }
    }

    // MARK: - User Actions (via VPNManager IPC)

    /// Start interactive login flow without enabling the system VPN tunnel.
    /// Login runs a temporary in-app Go backend so the browser auth flow can
    /// complete before the user chooses to turn AwgScale on.
    func startLogin(controlURL: String? = nil) {
        guard !isLoggingOut else {
            lastError = "Wait for logout to finish before signing in."
            return
        }
        guard !isLoggingIn else { return }
        guard !shouldProtectExistingSessionFromLoginStart else {
            lastError = "Already signed in. Disconnect or log out before starting a new login."
            return
        }
        guard let selectedControlServerURL = resolvedLoginControlServerURL(controlURL) else {
            lastError = "Enter a valid http or https control server URL."
            return
        }

        invalidateActiveLoginAttempt()
        loginBackend.stop()
        clearSharedLoginState()
        clearPersistedGoState()
        loginCompletionPollTask?.cancel()
        loginCompletionPollTask = nil
        let loginAttemptID = UUID()
        activeLoginAttemptID = loginAttemptID
        activeLoginControlServerURL = selectedControlServerURL
        isLoggingIn = true
        isAwaitingMachineAuth = false
        loginMachineAuthPending = false
        loginBrowserWasPresented = false
        lastError = nil

        loginStartTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.activeLoginAttemptID == loginAttemptID {
                    self.loginStartTask = nil
                }
            }

            do {
                try await loginBackend.start { [weak self] data in
                    self?.handleLoginBackendNotify(data, loginAttemptID: loginAttemptID)
                }
            } catch {
                failActiveLogin(
                    "Login backend failed to start: \(describeError(error))",
                    loginAttemptID: loginAttemptID
                )
                return
            }

            guard isActiveLoginAttempt(loginAttemptID) else { return }
            await setLoginBackendWantRunning(false)
            guard isActiveLoginAttempt(loginAttemptID) else { return }

            // Set the control URL for every attempt. In particular, official
            // login must overwrite any previously persisted Headscale URL.
            do {
                let prefs = MaskedPrefs.setControlURL(selectedControlServerURL)
                let updatedPrefsData = try await editLoginBackendPrefs(prefs)
                guard isActiveLoginAttempt(loginAttemptID) else { return }
                try await startLoginBackend(updatePrefsData: updatedPrefsData)
            } catch {
                failActiveLogin(
                    "Failed to set control server: \(describeError(error))",
                    loginAttemptID: loginAttemptID
                )
                return
            }

            guard isActiveLoginAttempt(loginAttemptID) else { return }
            do {
                let resp = try await loginBackend.startLoginInteractive()
                guard isActiveLoginAttempt(loginAttemptID) else { return }
                if let error = resp.error {
                    failActiveLogin(
                        "Login request failed: \(error)",
                        loginAttemptID: loginAttemptID
                    )
                }
            } catch {
                failActiveLogin(
                    "Login request failed: \(describeError(error))",
                    loginAttemptID: loginAttemptID
                )
            }
        }
    }

    private func isActiveLoginAttempt(_ loginAttemptID: UUID) -> Bool {
        !Task.isCancelled
            && isLoggingIn
            && activeLoginAttemptID == loginAttemptID
    }

    private func invalidateActiveLoginAttempt() {
        loginCompletionTask?.cancel()
        loginCompletionTask = nil
        isCompletingAppLogin = false
        loginStartTask?.cancel()
        loginStartTask = nil
        activeLoginAttemptID = nil
        activeLoginControlServerURL = nil
    }

    private func failActiveLogin(_ message: String, loginAttemptID: UUID? = nil) {
        if let loginAttemptID, activeLoginAttemptID != loginAttemptID {
            return
        }

        invalidateActiveLoginAttempt()
        loginCompletionPollTask?.cancel()
        loginCompletionPollTask = nil
        isLoggingIn = false
        isAwaitingMachineAuth = false
        loginMachineAuthPending = false
        loginBrowserWasPresented = false
        browseToURL = nil
        loginBackend.stop()
        sharedDefaults?.removeObject(forKey: IPCConstants.keyBrowseToURL)
        sharedDefaults?.removeObject(forKey: IPCConstants.keyLoginFinished)
        sharedDefaults?.synchronize()
        lastError = message
    }

    private func editLoginBackendPrefs(_ prefs: MaskedPrefs) async throws -> Data {
        try await LocalAPIClient.login(loginBackend).patchPrefsReturningBody(prefs)
    }

    private func startLoginBackend(updatePrefsData: Data) async throws {
        try await LocalAPIClient.login(loginBackend).start(updatePrefsData: updatePrefsData)
    }

    private func describeError(_ error: Error) -> String {
        let nsError = error as NSError
        var parts = [nsError.localizedDescription]
        parts.append("domain=\(nsError.domain)")
        parts.append("code=\(nsError.code)")
        if !nsError.userInfo.isEmpty {
            parts.append("userInfo=\(nsError.userInfo)")
        }
        return parts.joined(separator: "; ")
    }

    private func handleLoginBackendNotify(_ data: Data, loginAttemptID: UUID? = nil) {
        if let loginAttemptID, activeLoginAttemptID != loginAttemptID {
            return
        }

        do {
            let notify = try JSONDecoder().decode(IpnNotify.self, from: data)
            persistLoginBackendSnapshot(notify)
            applyNotify(notify, fromLoginBackend: true)
        } catch {
            if loginAttemptID == nil || activeLoginAttemptID == loginAttemptID {
                lastError = "Failed to decode notification: \(error.localizedDescription)"
            }
        }
    }

    func loginBrowserDidDismiss() {
        guard isLoggingIn else { return }
        loginBrowserWasPresented = true
        browseToURL = nil
        if activeLoginAttemptID != nil || loginBackend.isRunning {
            startLoginCompletionPolling()
        }
    }

    func loginBrowserDidFail(_ error: Error) {
        failActiveLogin("Unable to open the sign-in page: \(error.localizedDescription)")
    }

    private func finishAppLogin() {
        guard !isLoggingOut else { return }
        guard loginBackend.isRunning else {
            invalidateActiveLoginAttempt()
            fetchCurrentProfile()
            return
        }
        guard !isCompletingAppLogin else { return }

        loginCompletionPollTask?.cancel()
        loginCompletionPollTask = nil
        isCompletingAppLogin = true
        loginCompletionTask = Task {
            defer {
                if !Task.isCancelled {
                    isCompletingAppLogin = false
                    loginCompletionTask = nil
                }
            }
            let backendState = await loginBackendState()
            guard !Task.isCancelled else { return }
            if backendState == .needsMachineAuth && canShowMachineAuthDuringLogin {
                showMachineAuthPending()
                isCompletingAppLogin = false
                startLoginCompletionPolling()
                return
            }

            await fetchCurrentProfileFromLoginBackend()
            guard !Task.isCancelled else { return }
            var finalBackendState = backendState
            if finalBackendState == nil {
                finalBackendState = await loginBackendState()
            }
            guard !Task.isCancelled else { return }
            if let finalBackendState = finalBackendState {
                ipnState = finalBackendState
            }
            if usesVPNPermission {
                loginBackend.stop()
            }
            isAwaitingMachineAuth = false
            loginMachineAuthPending = false
            loginBrowserWasPresented = false
            isLoggingIn = false
            activeLoginAttemptID = nil
            activeLoginControlServerURL = nil
            loginStartTask = nil
            isCompletingAppLogin = false
        }
    }

    func resumeAppBackendIfNeeded(vpnActive: Bool, allowColdStart: Bool = false) {
        guard !vpnActive,
              !loginBackend.isRunning,
              !isLoggingIn,
              (shouldResumeLoginBackendOnForeground || allowColdStart),
              !isBackendTransitionInProgress else { return }

        let coldStart = allowColdStart && !hasBackendSnapshot
        isResumingAppBackend = true
        if coldStart {
            isRestoringSession = true
        }

        Task { [weak self] in
            guard let self else { return }
            defer {
                isResumingAppBackend = false
                if coldStart {
                    isRestoringSession = false
                }
            }

            do {
                try await loginBackend.start { [weak self] data in
                    self?.handleLoginBackendNotify(data)
                }
            } catch {
                return
            }

            guard let backendState = await loginBackendState() else {
                loginBackend.stop()
                return
            }

            ipnState = backendState

            switch backendState {
            case .needsLogin, .noState:
                if coldStart, await restoreProfileOnlyFromLoginBackend() {
                    ipnState = .stopped
                } else {
                    loginBackend.stop()
                }
            case .needsMachineAuth:
                guard canShowMachineAuthDuringLogin else {
                    resetStaleLoginState()
                    return
                }
                showMachineAuthPending()
                startLoginCompletionPolling()
            default:
                isAwaitingMachineAuth = false
                loginMachineAuthPending = false
                await fetchCurrentProfileFromLoginBackend()
            }
        }
    }

    func foregroundResume(vpnActive: Bool) {
        // Profile operations may be awaiting LocalAPI on a temporary in-app
        // backend. Let the lease release it instead of interrupting the request
        // during a foreground transition.
        guard profileBackendLeaseCount == 0 else { return }

        if !usesVPNPermission {
            guard !isBackendTransitionInProgress else { return }
            resumeAppBackendIfNeeded(vpnActive: false, allowColdStart: true)
            return
        }

        if vpnActive {
            invalidateActiveLoginAttempt()
            loginCompletionPollTask?.cancel()
            loginCompletionPollTask = nil
            isLoggingIn = false
            browseToURL = nil
            loginBackend.stop()
            Task {
                await refreshTunnelStatus()
            }
            return
        }

        guard !isBackendTransitionInProgress else {
            // The active transition owns the backend. A foreground event can
            // arrive while its LocalAPI request is suspended; do not tear it down.
            return
        }

        guard shouldResumeLoginBackendOnForeground else {
            loginBackend.stop()
            return
        }

        resumeAppBackendIfNeeded(vpnActive: false)
    }

    func refreshTunnelStatus() async {
        guard let vpn = vpnManager else { return }

        do {
            let json = try await LocalAPIClient.vpn(vpn).statusObject(timeout: 3000)

            if let backendState = json["BackendState"] as? String,
               let state = IpnState(backendState: backendState) {
                ipnState = state
            }

            if ipnState != .needsLogin && ipnState != .noState {
                await fetchCurrentProfileFromVPNBackend()
            }

            lastError = nil
        } catch {
            // The tunnel can be connecting when the app first becomes active.
        }
    }

    private func startLoginCompletionPolling() {
        guard loginCompletionPollTask == nil else { return }

        loginCompletionPollTask = Task { [weak self] in
            guard let self else { return }

            for _ in 0..<120 {
                guard !Task.isCancelled,
                      self.loginBackend.isRunning,
                      self.isLoggingIn || self.ipnState == .needsMachineAuth else { break }

                if await self.loginBackendHasCompletedLogin() {
                    self.browseToURL = nil
                    self.finishAppLogin()
                    return
                }

                if await self.loginBackendNeedsMachineAuth() {
                    self.showMachineAuthPending()
                    self.loginCompletionPollTask = nil
                    return
                }

                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }

            if !Task.isCancelled {
                self.loginCompletionPollTask = nil
            }
        }
    }

    private func loginBackendHasCompletedLogin() async -> Bool {
        guard let backendState = await loginBackendState() else { return false }

        switch backendState {
        case .needsLogin, .noState, .needsMachineAuth:
            return false
        default:
            return true
        }
    }

    private func loginBackendNeedsMachineAuth() async -> Bool {
        await loginBackendState() == .needsMachineAuth
    }

    private func loginBackendState() async -> IpnState? {
        guard let status = await loginBackendStatusJSON(),
              let backendState = status["BackendState"] as? String else {
            return nil
        }

        return IpnState(backendState: backendState)
    }

    private func loginBackendStatusJSON(timeout: Int = 3000) async -> [String: Any]? {
        do {
            return try await LocalAPIClient.login(loginBackend).statusObject(timeout: timeout)
        } catch {
            return nil
        }
    }

    func refreshMachineAuthStatus() async -> Bool {
        if loginBackend.isRunning {
            guard let backendState = await loginBackendState() else { return false }
            ipnState = backendState

            switch backendState {
            case .needsMachineAuth:
                showMachineAuthPending()
                return false
            case .needsLogin, .noState:
                return false
            default:
                isLoggingIn = false
                isAwaitingMachineAuth = false
                loginMachineAuthPending = false
                browseToURL = nil
                finishAppLogin()
                return true
            }
        }

        loadSharedState()
        return ipnState != .needsMachineAuth
    }

    func loadMachineAuthDeviceInfo() async -> (hostname: String, nodeKey: String?)? {
        if loginBackend.isRunning,
           let status = await loginBackendStatusJSON(),
           let selfStatus = status["Self"] as? [String: Any] {
            return (
                hostname: selfStatus["HostName"] as? String ?? "Unknown",
                nodeKey: selfStatus["PublicKey"] as? String
            )
        }

        guard let vpn = vpnManager else { return nil }

        do {
            let json = try await LocalAPIClient.vpn(vpn).statusObject()
            guard let selfStatus = json["Self"] as? [String: Any] else { return nil }

            return (
                hostname: selfStatus["HostName"] as? String ?? "Unknown",
                nodeKey: selfStatus["PublicKey"] as? String
            )
        } catch {
            return nil
        }
    }

    private func setLoginBackendWantRunning(_ wantRunning: Bool) async {
        do {
            try await LocalAPIClient.login(loginBackend).setWantRunning(wantRunning)
        } catch {
            lastError = "Failed to update login preferences: \(error.localizedDescription)"
        }
    }

    private func waitForBackendReady(_ vpn: VPNManager) async -> String? {
        var lastReadinessError = vpn.lastError

        for _ in 0..<25 {
            let status = vpn.updateStatusFromConnection()
            if status == .connected || status == .reasserting {
                break
            }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }

        let deadline = Date().addingTimeInterval(35)

        while Date() < deadline {
            switch vpn.updateStatusFromConnection() {
            case .disconnected, .invalid:
                return "VPN tunnel stopped before LocalAPI became ready"
            case .disconnecting:
                return "VPN tunnel is disconnecting before LocalAPI became ready"
            default:
                break
            }

            if let extensionError = sharedDefaults?.string(forKey: IPCConstants.keyLastError), !extensionError.isEmpty {
                lastReadinessError = extensionError
            }

            do {
                let resp = try await LocalAPIClient.vpn(vpn).statusResponse(timeout: 1000)
                if resp.error == nil {
                    return nil
                }
                lastReadinessError = resp.error
            } catch {
                lastReadinessError = error.localizedDescription
            }

            try? await Task.sleep(nanoseconds: 200_000_000)
        }

        return lastReadinessError ?? "timed out waiting for LocalAPI"
    }

    private func waitForBackendRunning(_ vpn: VPNManager, requireNetMap: Bool = false) async -> String? {
        var lastState = "Starting"
        let tolerateTransientUnauthenticated = hasBackendSnapshot || isBackendTransitionInProgress
        let transientUnauthenticatedDeadline = Date().addingTimeInterval(12)

        let deadline = Date().addingTimeInterval(60)

        while Date() < deadline {
            switch vpn.updateStatusFromConnection() {
            case .disconnected, .invalid:
                return "VPN tunnel stopped before backend reached Running"
            case .disconnecting:
                return "VPN tunnel is disconnecting before backend reached Running"
            default:
                break
            }

            do {
                let json = try await LocalAPIClient.vpn(vpn).statusObject(timeout: 1000)
                if let backendState = json["BackendState"] as? String {
                    lastState = backendState
                    if let state = IpnState(backendState: backendState) {
                        ipnState = state
                    }
                    switch backendState {
                    case "Running":
                        if !requireNetMap || statusHasNetworkMap(json) {
                            return nil
                        }
                        lastState = "Running without network map"
                    case "NeedsLogin":
                        if tolerateTransientUnauthenticated && Date() < transientUnauthenticatedDeadline {
                            break
                        }
                        return "login is required"
                    case "NeedsMachineAuth":
                        if tolerateTransientUnauthenticated && Date() < transientUnauthenticatedDeadline {
                            break
                        }
                        showMachineAuthPending()
                        return "machine authorization is pending"
                    default:
                        break
                    }
                }
            } catch {
                lastState = error.localizedDescription
            }

            try? await Task.sleep(nanoseconds: 300_000_000)
        }

        return "timed out waiting for backend to run; last state: \(lastState)"
    }

    private func statusHasNetworkMap(_ status: [String: Any]) -> Bool {
        if let selfStatus = status["Self"] as? [String: Any], !selfStatus.isEmpty {
            return true
        }
        if let peers = status["Peer"] as? [String: Any], !peers.isEmpty {
            return true
        }
        return false
    }

    private func waitForVPNStopped(_ vpn: VPNManager) async throws {
        try await vpn.waitUntilTunnelStopped()
    }

    /// Log out and clear state only after the previous tunnel owner has stopped.
    @discardableResult
    func logout() -> Task<Void, Never>? {
        logout(stopTunnel: { [weak self] in
            guard let self else { throw CancellationError() }
            if let vpn = self.vpnManager {
                // Logout can fail when the backend is already shutting down.
                // Stopping the system tunnel is still mandatory in that case.
                do {
                    _ = try await LocalAPIClient.vpn(vpn).logout()
                } catch {
                    NSLog("LocalAPI logout failed; stopping the tunnel: \(error)")
                }
                vpn.disconnect()
                try await self.waitForVPNStopped(vpn)
            }
        })
    }

    /// Keep ownership of the state transition across the asynchronous stop.
    /// The stop action is injectable so tests can hold/fail the real boundary.
    @discardableResult
    func logout(stopTunnel: @escaping @MainActor () async throws -> Void) -> Task<Void, Never>? {
        guard !isAwgOperationInProgress else {
            lastError = "Wait for the current AWG configuration change to finish before logging out."
            return nil
        }
        guard profileBackendLeaseCount == 0 else {
            lastError = "Wait for profile management to finish before logging out."
            return nil
        }
        guard !isBackendTransitionInProgress else {
            lastError = "Wait for the current connection change to finish before logging out."
            return nil
        }
        isLoggingOut = true
        invalidateActiveLoginAttempt()
        isLoggingIn = false
        loginCompletionPollTask?.cancel()
        loginCompletionPollTask = nil
        loginBackend.stop()

        let task = Task {
            defer {
                isLoggingOut = false
                logoutTask = nil
            }
            do {
                try Task.checkCancellation()
                try await stopTunnel()
                try Task.checkCancellation()
            } catch {
                lastError = "Could not finish logging out: \(error.localizedDescription)"
                return
            }

            clearSharedLoginState()
            clearPersistedGoState()
            clearInMemorySessionState()
        }
        logoutTask = task
        return task
    }

    func cancelLogin() {
        logout()
    }

    /// Toggle VPN on/off via prefs edit.
    func setWantRunning(_ wantRunning: Bool) {
        guard !isLoggingOut else {
            lastError = "Wait for logout to finish before changing the connection."
            return
        }
        guard !isAwgOperationInProgress else {
            lastError = "Wait for the current AWG configuration change to finish."
            return
        }
        guard profileBackendLeaseCount == 0 else {
            lastError = "Wait for profile management to finish before changing the connection."
            return
        }
        guard !isBackendTransitionInProgress else {
            lastError = "Wait for the current connection change to finish."
            return
        }
        if !usesVPNPermission {
            setAppBackendWantRunning(wantRunning)
            return
        }

        guard let vpn = vpnManager else { return }
        guard pendingWantRunning != wantRunning else { return }

        pendingWantRunning = wantRunning
        updateCachedPrefs(wantRunning: wantRunning)

        Task {
            var shouldRefreshAwgAfterTransition = false
            defer {
                pendingWantRunning = nil
                if shouldRefreshAwgAfterTransition {
                    refreshAwgStatusForTunnelChange()
                }
            }

            do {
                lastError = nil

                if !wantRunning {
                    sharedDefaults?.removeObject(forKey: IPCConstants.keyLastError)
                    if vpn.isTunnelActive {
                        do {
                            try await LocalAPIClient.vpn(vpn).setWantRunning(false, timeout: 1000)
                        } catch {
                            NSLog("Ignoring WantRunning=false persistence during VPN stop: \(error)")
                        }
                        await vpn.prepareToDisconnect()
                    }
                    vpn.disconnect()
                    loginBackend.stop()
                    ipnState = .stopped
                    try await waitForVPNStopped(vpn)
                    sharedDefaults?.removeObject(forKey: IPCConstants.keyLastError)
                    lastError = nil
                    return
                }

                ipnState = .starting
                sharedDefaults?.removeObject(forKey: IPCConstants.keyLastError)
                sharedDefaults?.set(IpnState.starting.rawValue, forKey: IPCConstants.keyIPNState)
                loginCompletionPollTask?.cancel()
                loginCompletionPollTask = nil
                loginBackend.stop()

                try await connectVPNAndSetWantRunningWithRetry(vpn)
                await refreshTunnelStatus()
                shouldRefreshAwgAfterTransition = true
            } catch {
                lastError = "Failed to update preferences: \(error.localizedDescription)"
                if wantRunning {
                    await cleanupVPNStartFailure(vpn, error: error)
                } else {
                    vpn.disconnect()
                    loginBackend.stop()
                    ipnState = .stopped
                }
            }
        }
    }

    private func setAppBackendWantRunning(_ wantRunning: Bool) {
        guard pendingWantRunning != wantRunning else { return }

        pendingWantRunning = wantRunning
        updateCachedPrefs(wantRunning: wantRunning)

        Task {
            var shouldRefreshAwgAfterTransition = false
            defer {
                pendingWantRunning = nil
                if shouldRefreshAwgAfterTransition {
                    refreshAwgStatusForTunnelChange()
                }
            }

            do {
                lastError = nil
                sharedDefaults?.removeObject(forKey: IPCConstants.keyLastError)

                if !wantRunning {
                    if loginBackend.isRunning {
                        do {
                            try await LocalAPIClient.login(loginBackend).setWantRunning(false, timeout: 1000)
                        } catch {
                            NSLog("Ignoring WantRunning=false persistence during app-only stop: \(error)")
                        }
                    }
                    loginBackend.stop()
                    ipnState = .stopped
                    sharedDefaults?.set(IpnState.stopped.rawValue, forKey: IPCConstants.keyIPNState)
                    sharedDefaults?.synchronize()
                    return
                }

                ipnState = .starting
                sharedDefaults?.set(IpnState.starting.rawValue, forKey: IPCConstants.keyIPNState)
                sharedDefaults?.synchronize()
                loginCompletionPollTask?.cancel()
                loginCompletionPollTask = nil

                try await ensureAppBackendReadyForControlPlane()
                try await LocalAPIClient.login(loginBackend).setWantRunning(true)

                if let runningError = await waitForAppBackendRunning(requireNetMap: true) {
                    throw VPNError.backendNotReady(runningError)
                }

                await fetchCurrentProfileFromLoginBackend()
                shouldRefreshAwgAfterTransition = true
            } catch {
                lastError = "Failed to update app-only connection: \(error.localizedDescription)"
                updateCachedPrefs(wantRunning: false)
                ipnState = .stopped
                sharedDefaults?.set(IpnState.stopped.rawValue, forKey: IPCConstants.keyIPNState)
                sharedDefaults?.synchronize()
                if wantRunning {
                    loginBackend.stop()
                }
            }
        }
    }

    private func waitForAppBackendRunning(requireNetMap: Bool = false) async -> String? {
        var lastState = "Starting"
        let tolerateTransientUnauthenticated = hasBackendSnapshot || isBackendTransitionInProgress
        let transientUnauthenticatedDeadline = Date().addingTimeInterval(12)
        let deadline = Date().addingTimeInterval(60)

        while Date() < deadline {
            guard loginBackend.isRunning else {
                return "app backend stopped before reaching Running"
            }

            do {
                let json = try await LocalAPIClient.login(loginBackend).statusObject(timeout: 1000)
                if let backendState = json["BackendState"] as? String {
                    lastState = backendState
                    if let state = IpnState(backendState: backendState) {
                        ipnState = state
                    }
                    switch backendState {
                    case "Running":
                        if !requireNetMap || statusHasNetworkMap(json) {
                            return nil
                        }
                        lastState = "Running without network map"
                    case "NeedsLogin":
                        if tolerateTransientUnauthenticated && Date() < transientUnauthenticatedDeadline {
                            break
                        }
                        return "login is required"
                    case "NeedsMachineAuth":
                        if tolerateTransientUnauthenticated && Date() < transientUnauthenticatedDeadline {
                            break
                        }
                        showMachineAuthPending()
                        return "machine authorization is pending"
                    default:
                        break
                    }
                }
            } catch {
                lastState = error.localizedDescription
            }

            try? await Task.sleep(nanoseconds: 300_000_000)
        }

        return "timed out waiting for app backend to run; last state: \(lastState)"
    }

    private func connectVPNAndSetWantRunning(_ vpn: VPNManager, requireNetMap: Bool = false) async throws {
        try await vpn.connectTunnel()
        if let readinessError = await waitForBackendReady(vpn) {
            throw VPNError.backendNotReady(readinessError)
        }

        try await LocalAPIClient.vpn(vpn).setWantRunning(true)

        if let runningError = await waitForBackendRunning(vpn, requireNetMap: requireNetMap) {
            throw VPNError.backendNotReady(runningError)
        }
    }

    private func connectVPNAndSetWantRunningWithRetry(_ vpn: VPNManager, requireNetMap: Bool = false) async throws {
        do {
            try await connectVPNAndSetWantRunning(vpn, requireNetMap: requireNetMap)
        } catch {
            guard shouldRetryVPNStartAfterFailure(error) else { throw error }
            NSLog("Retrying VPN start after recoverable first-start failure: \(error)")
            vpn.disconnect()
            try await waitForVPNStopped(vpn)
            try await Task.sleep(nanoseconds: 1_000_000_000)
            sharedDefaults?.removeObject(forKey: IPCConstants.keyLastError)
            try await connectVPNAndSetWantRunning(vpn, requireNetMap: requireNetMap)
        }
    }

    private func cleanupVPNStartFailure(_ vpn: VPNManager, error: Error) async {
        vpn.disconnect()
        do {
            try await waitForVPNStopped(vpn)
        } catch {
            lastError = error.localizedDescription
            return
        }
        if shouldClearSessionAfterVPNStartFailure(error) {
            clearBackendSnapshotState()
            ipnState = .needsLogin
            sharedDefaults?.set(IpnState.needsLogin.rawValue, forKey: IPCConstants.keyIPNState)
        } else {
            updateCachedPrefs(wantRunning: false)
            ipnState = .stopped
            sharedDefaults?.set(IpnState.stopped.rawValue, forKey: IPCConstants.keyIPNState)
        }
        sharedDefaults?.synchronize()
    }

    private func shouldRetryVPNStartAfterFailure(_ error: Error) -> Bool {
        if case VPNError.ipcTimeout = error {
            return true
        }

        guard case VPNError.backendNotReady(let message) = error else { return false }
        let lowercased = message.lowercased()
        if lowercased.contains("login is required") || lowercased.contains("machine authorization") {
            return false
        }
        return lowercased.contains("tunnel stopped") ||
            lowercased.contains("disconnecting") ||
            lowercased.contains("packet tunnel ipc") ||
            lowercased.contains("no active vpn session") ||
            lowercased.contains("timed out waiting for localapi") ||
            lowercased.contains("timed out waiting for backend")
    }

    private func shouldClearSessionAfterVPNStartFailure(_ error: Error) -> Bool {
        guard case VPNError.backendNotReady(let message) = error else { return false }
        let lowercased = message.lowercased()
        return lowercased.contains("login is required") || lowercased.contains("machine authorization")
    }

    /// Fetch the current login profile from the backend.
    func fetchCurrentProfile() {
        Task {
            do {
                currentProfile = try await activeLocalAPIClient().currentProfile()
            } catch {
                // Profile fetch is best-effort; don't show error to user
            }
        }
    }

    private struct ProfileClientLease {
        let client: LocalAPIClient
        let usesLoginBackend: Bool
        let mutatesProfiles: Bool
    }

    private func acquireProfileClient(mutatingProfiles: Bool = false) async throws -> ProfileClientLease {
        guard !isBackendTransitionInProgress else {
            throw LoginFlowError.localAPI("Network backend is busy")
        }
        guard !isLoggingIn,
              !isAwaitingMachineAuth,
              !isCompletingAppLogin,
              !loginMachineAuthPending else {
            throw LoginFlowError.localAPI("Finish the current sign-in before managing profiles")
        }

        profileBackendLeaseCount += 1
        if mutatingProfiles {
            prepareAwgStateForProfileMutation()
        }
        if usesVPNPermission, let vpn = vpnManager {
            var vpnStatus = vpn.updateStatusFromConnection()
            if vpnStatus == .invalid {
                // The manager loads asynchronously at app launch. Resolve the
                // real system status before deciding that it is safe to start
                // another Go backend against the shared state directory.
                vpnStatus = await vpn.refreshStatus()
            }
            switch vpnStatus {
            case .connected, .reasserting:
                return ProfileClientLease(
                    client: .vpn(vpn),
                    usesLoginBackend: false,
                    mutatesProfiles: mutatingProfiles
                )
            case .connecting, .disconnecting:
                profileBackendLeaseCount = max(0, profileBackendLeaseCount - 1)
                if mutatingProfiles {
                    scheduleAwgRefreshAfterProfileMutation()
                }
                throw LoginFlowError.localAPI("Wait for the VPN transition to finish")
            default:
                break
            }
        }

        do {
            if let startTask = profileBackendStartTask {
                try await startTask.value
            } else if !loginBackend.isRunning {
                if usesVPNPermission {
                    profileStartedTemporaryBackend = true
                }
                let handlesNotifications = !usesVPNPermission
                let startTask = Task { [weak self] in
                    guard let self else {
                        throw LoginFlowError.localAPI("Profile backend was released")
                    }
                    try await loginBackend.start { [weak self] data in
                        guard handlesNotifications else { return }
                        self?.handleLoginBackendNotify(data)
                    }
                }
                profileBackendStartTask = startTask
                do {
                    try await startTask.value
                    profileBackendStartTask = nil
                } catch {
                    profileBackendStartTask = nil
                    throw error
                }
            }
        } catch {
            profileBackendLeaseCount = max(0, profileBackendLeaseCount - 1)
            if profileBackendLeaseCount == 0, profileStartedTemporaryBackend {
                profileStartedTemporaryBackend = false
                loginBackend.stop()
            }
            if mutatingProfiles {
                scheduleAwgRefreshAfterProfileMutation()
            }
            throw error
        }

        return ProfileClientLease(
            client: .login(loginBackend),
            usesLoginBackend: true,
            mutatesProfiles: mutatingProfiles
        )
    }

    private func releaseProfileClient(_ lease: ProfileClientLease) {
        profileBackendLeaseCount = max(0, profileBackendLeaseCount - 1)
        if lease.usesLoginBackend,
           profileBackendLeaseCount == 0,
           profileStartedTemporaryBackend {
            profileStartedTemporaryBackend = false
            loginBackend.stop()
        }
        if lease.mutatesProfiles {
            scheduleAwgRefreshAfterProfileMutation()
        }
    }

    private func updateProfileFromManagementBackend(_ profile: LoginProfile) {
        let profileChanged = currentProfile?.ID != profile.ID
        if profileChanged, usesVPNPermission, profileStartedTemporaryBackend {
            clearBackendSnapshotState()
            ipnState = .stopped
            if let defaults = sharedDefaults {
                clearSharedBackendSnapshot(defaults)
                defaults.set(IpnState.stopped.rawValue, forKey: IPCConstants.keyIPNState)
                defaults.synchronize()
            }
        }
        currentProfile = profile
    }

    func profilesForManagement() async throws -> [LoginProfile] {
        let lease = try await acquireProfileClient()
        defer { releaseProfileClient(lease) }
        let profiles = try await lease.client.listProfiles()
        if let profile = try? await lease.client.currentProfile() {
            updateProfileFromManagementBackend(profile)
        }
        return profiles
    }

    func switchProfileForManagement(id: String) async throws -> [LoginProfile] {
        let lease = try await acquireProfileClient(mutatingProfiles: true)
        defer { releaseProfileClient(lease) }

        try await lease.client.switchProfile(id: id)
        updateProfileFromManagementBackend(try await lease.client.currentProfile())
        return try await lease.client.listProfiles()
    }

    func deleteProfileForManagement(id: String) async throws -> [LoginProfile] {
        let lease = try await acquireProfileClient(mutatingProfiles: true)
        defer { releaseProfileClient(lease) }

        try await lease.client.deleteProfile(id: id)
        return try await lease.client.listProfiles()
    }

    func addProfileForManagement(authKey: String, controlURL: String) async throws {
        let lease = try await acquireProfileClient(mutatingProfiles: true)
        defer { releaseProfileClient(lease) }

        let previousProfileID = currentProfile?.ID
        var createdProfileID: String?
        do {
            try await lease.client.newProfile()
            if let createdProfile = try? await lease.client.currentProfile() {
                createdProfileID = createdProfile.ID
            }
            try await lease.client.patchPrefs(.setControlURL(controlURL))
            try await lease.client.login(authKey: authKey)
            updateProfileFromManagementBackend(try await lease.client.currentProfile())
        } catch {
            if let previousProfileID {
                try? await lease.client.switchProfile(id: previousProfileID)
                if let previousProfile = try? await lease.client.currentProfile() {
                    updateProfileFromManagementBackend(previousProfile)
                }
            }
            if let createdProfileID, createdProfileID != previousProfileID {
                try? await lease.client.deleteProfile(id: createdProfileID)
            }
            throw error
        }
    }

    private func fetchCurrentProfileFromVPNBackend() async {
        guard let vpn = vpnManager else { return }

        do {
            currentProfile = try await LocalAPIClient.vpn(vpn).currentProfile()
        } catch {
            // Profile fetch is best-effort; the tunnel status is authoritative for routing.
        }
    }

    private func fetchCurrentProfileFromLoginBackend() async {
        do {
            let profile = try await LocalAPIClient.login(loginBackend).currentProfile()
            try Task.checkCancellation()
            currentProfile = profile
        } catch {
            // Profile fetch is best-effort; login state has already been saved by the backend.
        }
    }

    private func restoreProfileOnlyFromLoginBackend() async -> Bool {
        do {
            currentProfile = try await LocalAPIClient.login(loginBackend).currentProfile()
            return true
        } catch {
            return false
        }
    }

    // MARK: - AWG Sync

    func refreshAwgStatus(showMessages: Bool = true, force: Bool = true) {
        if awgPeersLoading {
            let currentPeerFingerprint = awgPeerRefreshFingerprint()
            if awgRefreshNeedsFollowUp(
                force: force,
                activePeerFingerprint: awgActiveRefreshPeerFingerprint,
                currentPeerFingerprint: currentPeerFingerprint
            ) {
                // Sticky until completion: this also covers A→B→A peer churn
                // and a forced refresh requested by a newer tunnel/backend.
                awgRefreshPending = true
            }
            if showMessages { awgStatusMessage = "AWG status refresh already in progress" }
            return
        }
        if isAwgOperationInProgress {
            // Applying a config can emit tunnel/netmap refresh requests while
            // prefs and the backend are still restarting. Run exactly one
            // fresh discovery after the operation instead of dropping it or
            // querying a backend that is about to be replaced.
            awgOperationCoordinator.queueRefresh()
            if showMessages { awgStatusMessage = "AWG status refresh queued" }
            return
        }
        guard !peers.isEmpty else {
            if showMessages { awgStatusMessage = "No peers available to check" }
            return
        }
        guard !isBackendTransitionInProgress else {
            if showMessages { awgStatusMessage = "Network is busy, try refreshing again shortly" }
            return
        }
        if usesVPNPermission && vpnManager?.isTunnelActive != true && hasBackendSnapshot {
            if showMessages { awgStatusMessage = "Connect VPN to refresh AWG status" }
            return
        }
        if !usesVPNPermission && !appNetworkIsActive && hasBackendSnapshot {
            if showMessages { awgStatusMessage = "Connect app network to refresh AWG status" }
            return
        }
        let currentPeerFingerprint = awgPeerRefreshFingerprint()
        if !force, awgPeersLoaded, awgLastRefreshPeerFingerprint == currentPeerFingerprint, let awgLastRefresh,
           Date().timeIntervalSince(awgLastRefresh) < awgRefreshInterval {
            if showMessages { awgStatusMessage = "AWG status is already up to date" }
            return
        }
        awgPeersLoading = true
        awgActiveRefreshPeerFingerprint = currentPeerFingerprint
        isAwgStatusRefreshing = true
        if showMessages { awgStatusMessage = "Refreshing AWG status..." }
        awgRefreshGeneration &+= 1
        let generation = awgRefreshGeneration
        awgRefreshTask = Task { [weak self] in
            await self?.performAwgRefresh(
                generation: generation,
                startingPeerFingerprint: currentPeerFingerprint,
                showMessages: showMessages
            )
        }
    }

    private func performAwgRefresh(
        generation: UInt64,
        startingPeerFingerprint: Set<String>,
        showMessages: Bool
    ) async {
        defer { finishAwgRefresh(generation: generation) }

        let loadedPeers = await loadAwgPeersStatusOnce(
            showMessages: showMessages,
            generation: generation
        )
        guard isCurrentAwgRefresh(generation) else { return }
        _ = await loadLocalAwgStatusOnce(
            showMessages: showMessages,
            refreshGeneration: generation
        )
        guard isCurrentAwgRefresh(generation) else { return }

        let latestPeerFingerprint = awgPeerRefreshFingerprint()
        if latestPeerFingerprint != startingPeerFingerprint {
            awgRefreshPending = true
        }
        if loadedPeers {
            awgPeersLoaded = true
            awgLastRefresh = Date()
            awgLastRefreshPeerFingerprint = startingPeerFingerprint
        }
    }

    private func finishAwgRefresh(generation: UInt64) {
        guard generation == awgRefreshGeneration else { return }
        awgRefreshTask = nil
        awgPeersLoading = false
        awgActiveRefreshPeerFingerprint = []
        isAwgStatusRefreshing = false

        guard awgRefreshPending else { return }
        awgRefreshPending = false
        if peers.isEmpty {
            awgPeersData = [:]
            awgPeersStatus = [:]
            awgPeersLoaded = false
            awgLastRefresh = nil
            awgLastRefreshPeerFingerprint = []
        } else {
            // Follow-up scans caused by peer churn stay silent so a background
            // netmap update never creates another toast.
            refreshAwgStatus(showMessages: false, force: true)
        }
    }

    private func invalidateAwgRefresh() {
        awgRefreshGeneration &+= 1
        awgRefreshTask?.cancel()
        awgRefreshTask = nil
        awgPeersLoading = false
        awgRefreshPending = false
        awgActiveRefreshPeerFingerprint = []
        isAwgStatusRefreshing = false
    }

    func prepareAwgStateForProfileMutation() {
        // A profile mutation changes the identity/netmap behind LocalAPI. Stop
        // both in-flight discovery and standalone prefs reads before sending
        // switch/delete/new/login so Profile A can never repopulate Profile B.
        invalidateAwgRefresh()
        localAwgReadGeneration &+= 1
        awgPeersStatus = [:]
        awgPeersData = [:]
        localAwgStatus = false
        currentAwgConfig = nil
        awgStatusMessage = nil
        showQuicConfirmation = false
        transportError = nil
        awgPeersLoaded = false
        awgLastRefresh = nil
        awgLastRefreshPeerFingerprint = []
    }

    private func scheduleAwgRefreshAfterProfileMutation() {
        guard profileBackendLeaseCount == 0 else { return }
        if peers.isEmpty {
            Task { [weak self] in
                await self?.loadLocalAwgStatusOnce(showMessages: false)
            }
        } else {
            refreshAwgStatus(showMessages: false, force: true)
        }
    }

    private func isCurrentAwgRefresh(_ generation: UInt64) -> Bool {
        generation == awgRefreshGeneration && !Task.isCancelled
    }

    private func loadAwgPeersStatusOnce(showMessages: Bool, generation: UInt64) async -> Bool {
        do {
            let awgPeers = try await activeLocalAPIClient().awgPeers()
            guard isCurrentAwgRefresh(generation) else { return false }
            let currentNodeKeys = Set(peers.compactMap { canonicalAwgNodeKey($0.nodeKey) })
            let currentAwgPeers = awgPeers.filter {
                guard let nodeKey = canonicalAwgNodeKey($0.nodeKey) else { return false }
                return currentNodeKeys.contains(nodeKey)
            }

            var dataMap: [String: AwgPeerResult] = [:]

            for peer in currentAwgPeers {
                for key in awgKeyCandidates(peer.nodeKey) {
                    dataMap[key] = preferredAwgPeer(existing: dataMap[key], new: peer)
                }
                for key in peerKeyCandidates(peer.hostname) {
                    dataMap[key] = preferredAwgPeer(existing: dataMap[key], new: peer)
                }
            }

            pruneAwgPeerCache(to: currentNodeKeys)
            mergeAwgPeerStatus(dataMap: dataMap)

            if showMessages {
                let awgCount = currentAwgPeers.filter(\.hasAwgConfig).count
                let unavailableCount = currentAwgPeers.filter { $0.lookupError != nil }.count
                let determinedCount = currentAwgPeers.count - unavailableCount
                let total = currentAwgPeers.count
                if total > 0 {
                    if awgCount > 0 && unavailableCount > 0 {
                        awgStatusMessage = "Found \(awgCount)/\(determinedCount) reachable peers with AWG config; \(unavailableCount) temporarily unavailable"
                    } else if awgCount > 0 {
                        awgStatusMessage = "Found \(awgCount)/\(determinedCount) peers with AWG config"
                    } else if determinedCount == 0 {
                        awgStatusMessage = "Could not query AWG status from \(unavailableCount) peers; please retry"
                    } else if unavailableCount > 0 {
                        awgStatusMessage = "No AWG config found on \(determinedCount) checked peers; \(unavailableCount) could not be queried, please retry"
                    } else {
                        awgStatusMessage = "Checked \(determinedCount) peers, no AWG config found"
                    }
                } else {
                    awgStatusMessage = "No peers found"
                }
            }
            return true
        } catch {
            if showMessages, isCurrentAwgRefresh(generation) {
                awgStatusMessage = "Failed to get AWG config info: \(error.localizedDescription)"
            }
            return false
        }
    }

    func loadLocalAwgStatusOnce(
        showMessages: Bool,
        clientOverride: LocalAPIClient? = nil,
        refreshGeneration: UInt64? = nil,
        operationGeneration: UInt64? = nil
    ) async -> Bool {
        let operationGenerationAtStart = awgOperationCoordinator.generation
        let standaloneReadGeneration: UInt64?
        if refreshGeneration == nil, operationGeneration == nil {
            localAwgReadGeneration &+= 1
            standaloneReadGeneration = localAwgReadGeneration
        } else {
            standaloneReadGeneration = nil
        }
        do {
            let client: LocalAPIClient
            if let clientOverride {
                client = clientOverride
            } else {
                client = try await activeLocalAPIClient()
            }
            let prefs = try await client.localPrefs()
            if let refreshGeneration, !isCurrentAwgRefresh(refreshGeneration) {
                return false
            }
            if let operationGeneration, !isCurrentAwgOperation(operationGeneration) {
                return false
            }
            if let standaloneReadGeneration,
               standaloneReadGeneration != localAwgReadGeneration {
                // A newer Settings/copy read has already started. A delayed
                // response from this request must not roll its result back.
                return false
            }
            if operationGeneration == nil,
               (isAwgOperationInProgress ||
                !awgOperationCoordinator.isCurrent(operationGenerationAtStart)) {
                // A standalone Settings/copy read that straddles an apply is
                // stale even if it succeeds. Never let it overwrite the config
                // confirmed by the newer operation.
                return false
            }
            currentAwgConfig = prefs.AmneziaWG
            localAwgStatus = currentAwgConfig?.hasNonDefaultValues == true
            return true
        } catch {
            // A transport/backend failure means "unknown", not standard
            // WireGuard. Preserve the last confirmed config so a transient
            // LocalAPI outage cannot clear the settings form or AWG star.
            let refreshIsCurrent = refreshGeneration.map(isCurrentAwgRefresh) ?? true
            let operationIsCurrent = operationGeneration.map(isCurrentAwgOperation) ?? true
            let standaloneRequestIsCurrent = standaloneReadGeneration.map {
                $0 == localAwgReadGeneration
            } ?? true
            let standaloneReadIsCurrent = operationGeneration != nil ||
                (!isAwgOperationInProgress &&
                 awgOperationCoordinator.isCurrent(operationGenerationAtStart))
            if showMessages,
               refreshIsCurrent,
               operationIsCurrent,
               standaloneRequestIsCurrent,
               standaloneReadIsCurrent {
                awgStatusMessage = "Failed to get local AWG status: \(error.localizedDescription)"
            }
            return false
        }
    }

    func refreshLocalAwgStatusNow(showMessages: Bool = true) async {
        _ = await loadLocalAwgStatusOnce(showMessages: showMessages)
    }

    /// Load AWG status once per session when the network map is available.
    func loadAwgStatusIfNeeded() {
        guard !peers.isEmpty else { return }
        refreshAwgStatus(showMessages: false, force: false)
    }

    func refreshAwgStatusForTunnelChange() {
        guard !peers.isEmpty else { return }
        refreshAwgStatus(showMessages: false, force: true)
    }

    func peerHasAwgConfig(_ peer: PeerNode) -> Bool {
        if peer.isCurrentDevice {
            return localAwgStatus
        }
        return awgData(for: peer)?.hasAwgConfig == true
    }

    /// Sync AWG config from a remote peer to the local machine.
    func syncAwgConfigFromPeer(_ peer: PeerNode, timeout: Int = 30) {
        let hostname = peer.displayName

        if let blockReason = awgOperationStartBlockReason(
            isAnyAwgOperationInProgress: isAnyAwgOperationInProgress,
            isBackendTransitionInProgress: isBackendTransitionInProgress
        ) {
            awgStatusMessage = blockReason
            return
        }

        // Verify peer has AWG config
        let peerData = awgData(for: peer)

        if let lookupError = peerData?.lookupError {
            awgStatusMessage = "Could not verify AWG config on \(hostname): \(lookupError). Refresh and try again."
            return
        }

        if let peerData, peerData.isStandardWireGuard {
            awgStatusMessage = "Peer \(hostname) has no AWG config"
            return
        }

        let fullNodeKey = fullNodeKeyForAwgSync(peer: peer, peerData: peerData)

        guard let nodeKey = fullNodeKey, !nodeKey.isEmpty else {
            awgStatusMessage = "Cannot find nodeKey for peer \(hostname)"
            return
        }

        awgSyncInProgress = hostname
        let operationGeneration = beginAwgOperation()

        Task {
            defer {
                if isCurrentAwgOperation(operationGeneration) {
                    awgSyncInProgress = nil
                    finishAwgOperation(operationGeneration)
                }
            }

            do {
                let (client, vpn) = try await ensureBackendReadyForAwgSync()
                try requireCurrentAwgOperation(operationGeneration)
                if usesVPNPermission {
                    awgStatusMessage = "Waiting for peer connectivity..."
                    if let peerReadinessError = await waitForPeerReachableForAwgSync(client, vpn: vpn, peer: peer) {
                        try requireCurrentAwgOperation(operationGeneration)
                        throw LoginFlowError.localAPI(peerReadinessError)
                    }
                    try requireCurrentAwgOperation(operationGeneration)
                }
                awgStatusMessage = "Syncing AWG config from \(hostname)..."
                let request = AwgSyncApplyRequest(nodeKey: nodeKey, timeout: timeout)
                let appliedConfig = try await client.awgSyncApply(request)
                try requireCurrentAwgOperation(operationGeneration)
                awgOperationCoordinator.queueRefresh()
                currentAwgConfig = appliedConfig
                localAwgStatus = appliedConfig.hasNonDefaultValues
                awgStatusMessage = usesVPNPermission
                    ? "AWG config from \(hostname) applied, restarting VPN..."
                    : "AWG config from \(hostname) applied, restarting app network..."
                let restarted = await refreshBackendForAwgConfig()
                try requireCurrentAwgOperation(operationGeneration)
                guard restarted else {
                    throw LoginFlowError.localAPI(awgStatusMessage ?? "Network restart failed")
                }
                // A synced profile is non-zero; confirm native mode is running
                // and the profile actually reloaded before reporting success.
                try await verifyNativeAwgApplied(appliedConfig, operationGeneration: operationGeneration)
                awgStatusMessage = "AWG config from \(hostname) applied successfully"
            } catch {
                if isCurrentAwgOperation(operationGeneration) {
                    awgStatusMessage = parseAwgApplyError(error.localizedDescription, hostname: hostname)
                }
            }
        }
    }

    func clearAwgStatusMessage() {
        awgStatusMessage = nil
    }

    func applyManualAwgConfig(_ config: AmneziaWGPrefs) async throws {
        if let blockReason = awgOperationStartBlockReason(
            isAnyAwgOperationInProgress: isAnyAwgOperationInProgress,
            isBackendTransitionInProgress: isBackendTransitionInProgress
        ) {
            throw LoginFlowError.localAPI(blockReason)
        }
        let operationGeneration = beginAwgOperation()
        defer { finishAwgOperation(operationGeneration) }

        awgStatusMessage = config.hasNonDefaultValues ? "Applying AWG config..." : "Clearing AWG config..."

        let (client, _) = try await ensureBackendReadyForAwgSync()
        try requireCurrentAwgOperation(operationGeneration)
        try await applyAwgViaCoordinatedTransport(client, config: config)
        try requireCurrentAwgOperation(operationGeneration)
        awgOperationCoordinator.queueRefresh()

        currentAwgConfig = config
        localAwgStatus = config.hasNonDefaultValues

        let restarted = await refreshBackendForAwgConfig()
        try requireCurrentAwgOperation(operationGeneration)
        guard restarted else {
            throw LoginFlowError.localAPI(awgStatusMessage ?? "Network restart failed")
        }

        // Confirm the restarted engine is actually native and reloaded exactly
        // this profile before reporting success.
        try await verifyNativeAwgApplied(config, operationGeneration: operationGeneration)

        awgStatusMessage = config.hasNonDefaultValues ? "AWG config applied successfully" : "AWG config cleared"
    }

    // MARK: - Packet transport (QUIC)

    /// Reads managed packet-transport status through the active backend and
    /// publishes it. Safe to call opportunistically; a backend without the
    /// endpoint simply leaves the published defaults in place.
    func refreshTransportStatus() async {
        let generation = awgOperationCoordinator.generation
        guard let client = try? await activeLocalAPIClient(),
              let status = try? await client.transportStatus(),
              !Task.isCancelled, generation == awgOperationCoordinator.generation else { return }
        applyTransportStatus(status)
    }

    private func applyTransportStatus(_ status: TransportControlStatus) {
        transportActiveMode = status.activeMode
        transportDesiredMode = status.desiredMode
        transportPendingRestart = status.pendingRestart
        transportAvailable = status.available
    }

    /// Selects the direct native-IP QUIC carrier or returns to native, then
    /// restarts the serialized app backend or packet tunnel and *verifies* the
    /// newly active backend is actually running the selected mode before
    /// reporting success. Selecting QUIC clears any saved AWG profile in the
    /// core. QUIC here is direct native IP over an authenticated QUIC session,
    /// not WireGuard tunneled inside QUIC.
    private func setQuicTransport(_ enabled: Bool) async throws {
        if let blockReason = awgOperationStartBlockReason(
            isAnyAwgOperationInProgress: isAnyAwgOperationInProgress,
            isBackendTransitionInProgress: isBackendTransitionInProgress
        ) {
            throw LoginFlowError.localAPI(blockReason)
        }
        let operationGeneration = beginAwgOperation()
        defer { finishAwgOperation(operationGeneration) }

        awgStatusMessage = enabled ? "Enabling QUIC transport..." : "Switching to native transport..."

        let (client, _) = try await ensureBackendReadyForAwgSync()
        try requireCurrentAwgOperation(operationGeneration)

        let status = try await client.transportStatus()
        guard status.available else {
            throw LoginFlowError.localAPI("This build does not expose a managed packet transport.")
        }
        try requireCurrentAwgOperation(operationGeneration)
        let request: TransportControlRequest = enabled
            ? .selectQuic(expectedRevision: status.revision)
            : .selectNative(expectedRevision: status.revision)
        let staged: TransportControlStatus
        do {
            staged = try await stageTransport(client, request)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try requireCurrentAwgOperation(operationGeneration)
            throw LoginFlowError.localAPI("Could not confirm saving the transport change. \(error.localizedDescription)")
        }
        try requireCurrentAwgOperation(operationGeneration)
        applyTransportStatus(staged)
        awgOperationCoordinator.queueRefresh()

        // The public QUIC choice has one concrete implementation. Do not
        // accept a different saved mode merely because a request succeeded.
        let expectedMode = enabled ? "http3-ip" : "native"
        guard staged.desiredMode == expectedMode else {
            throw LoginFlowError.localAPI("The backend did not save the requested transport mode.")
        }

        let savedMessage = recordSavedTransport(staged)
        let restarted = await refreshBackendForAwgConfig()
        try requireCurrentAwgOperation(operationGeneration)
        guard restarted else {
            throw LoginFlowError.localAPI("\(savedMessage) Restart failed. Reconnect to activate the saved mode.")
        }

        let verified = try await verifyTransportLive(expectedMode: expectedMode, client: postRestartLocalAPIClient)
        try requireCurrentAwgOperation(operationGeneration)
        guard let verified else {
            throw LoginFlowError.localAPI("\(savedMessage) Activation is still unconfirmed. Check the connection before retrying.")
        }
        applyTransportStatus(verified)
        awgStatusMessage = enabled ? "QUIC transport active" : "Native transport active"
    }

    /// The core commits these changes before it restarts. A failed reconnect
    /// must not leave the old AWG profile available for display or export.
    func recordSavedTransport(_ status: TransportControlStatus) -> String {
        if TransportControlStatus.quicModes.contains(status.desiredMode), !status.awgConfigured {
            prefs?.AmneziaWG = nil
            currentAwgConfig = nil
            localAwgStatus = false
            return "QUIC was saved and the AWG profile was cleared."
        }
        return "The transport selection was saved."
    }

    func requestQuicTransport(_ enabled: Bool) {
        // Ask even when the cached profile is empty. A failed or stale prefs
        // read cannot establish that switching transports is non-destructive.
        if enabled {
            showQuicConfirmation = true
        } else {
            applyQuicSelection(false)
        }
    }

    func applyQuicSelection(_ enabled: Bool) {
        transportError = nil
        Task { @MainActor in
            do {
                try await setQuicTransport(enabled)
            } catch is CancellationError {
                // A newer operation owns the displayed state.
            } catch {
                transportError = error.localizedDescription
                awgStatusMessage = error.localizedDescription
                await refreshTransportStatus()
                _ = await loadLocalAwgStatusOnce(showMessages: false)
            }
        }
    }

    /// Persists an AWG profile. When a QUIC data plane is active or staged, the
    /// core requires a single coordinated operation that stages native mode and
    /// saves AWG together; otherwise the direct prefs path is used unchanged.
    private func applyAwgViaCoordinatedTransport(_ client: LocalAPIClient, config: AmneziaWGPrefs) async throws {
        if let status = try? await client.transportStatus(), status.available, status.isQuicSelected {
            let staged = try await stageTransport(client, .applyAWG(config, expectedRevision: status.revision))
            applyTransportStatus(staged)
        } else {
            try await client.patchPrefs(.setAmneziaWG(config))
        }
    }

    /// Stages a transport change. A revision (CAS) conflict is **not** replayed
    /// automatically: silently re-issuing against a newer revision could
    /// overwrite a concurrent external edit with stale intent. The conflict is
    /// surfaced so the caller/user can re-read and confirm fresh.
    private func stageTransport(
        _ client: LocalAPIClient,
        _ request: TransportControlRequest
    ) async throws -> TransportControlStatus {
        do {
            return try await client.configureTransport(request)
        } catch let LocalAPIError.unsuccessfulStatus(statusCode, _, _) where statusCode == 409 {
            await refreshTransportStatus()
            throw LoginFlowError.localAPI(
                "The transport profile changed elsewhere (revision conflict). No change was made — review the current transport state and try again."
            )
        }
    }

    /// A LocalAPI client bound directly to the backend that owns the tunnel
    /// after a restart, bypassing the mid-operation `isBackendTransitionInProgress`
    /// gate that `activeLocalAPIClient()` enforces. Used only for post-restart
    /// verification while an AWG/transport operation is still in progress.
    private func postRestartLocalAPIClient() -> LocalAPIClient? {
        if usesVPNPermission {
            guard let vpn = vpnManager, vpn.isTunnelActive else { return nil }
            return .vpn(vpn)
        }
        guard loginBackend.isRunning else { return nil }
        return .login(loginBackend)
    }

    /// Bound the whole poll, including a slow in-process bridge or IPC call.
    /// Only the owner of the current operation may publish the returned status.
    func verifyTransportLive(
        expectedMode: String,
        timeout: TimeInterval = 8,
        client: () -> LocalAPIClient?
    ) async throws -> TransportControlStatus? {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while true {
            try Task.checkCancellation()
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            let millis = Int(remaining * 1000)
            guard millis > 0 else { return nil }
            if let client = client() {
                var request: Task<Void, Never>?
                defer { request?.cancel() }
                do {
                    let status: TransportControlStatus = try await waitForTimedReply(timeoutSeconds: remaining) { finish in
                        request = Task {
                            do {
                                try Task.checkCancellation()
                                finish(.success(try await client.transportStatus(timeout: millis)))
                            } catch {
                                finish(.failure(error))
                            }
                        }
                    }
                    try Task.checkCancellation()
                    guard ProcessInfo.processInfo.systemUptime < deadline else { return nil }
                    if status.available, TransportVerification.isLive(status, expectedMode: expectedMode) {
                        return status
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    // A restarting backend can be temporarily unavailable.
                }
            }
            try Task.checkCancellation()
            let pause = min(0.3, deadline - ProcessInfo.processInfo.systemUptime)
            guard pause > 0 else { return nil }
            try await Task.sleep(nanoseconds: UInt64(pause * 1_000_000_000))
        }
    }

    /// After a native+AWG apply/sync restart, verify the running engine is
    /// actually native (not still QUIC / pending) and that the expected AWG
    /// profile was reloaded, before the caller may report success. Throws
    /// otherwise; never accepts a silently-false status reload.
    private func verifyNativeAwgApplied(_ expected: AmneziaWGPrefs, operationGeneration: UInt64) async throws {
        guard let client = postRestartLocalAPIClient() else {
            throw LoginFlowError.localAPI(
                "AWG applied but no active backend was available to confirm the reloaded profile. The change was not accepted."
            )
        }
        // Read fresh availability from the restarted backend rather than trust a
        // possibly-stale published flag. When a managed transport is present,
        // native mode must actually be running before AWG can be accepted.
        let status = try await verifyTransportLive(expectedMode: "native", client: postRestartLocalAPIClient)
        try requireCurrentAwgOperation(operationGeneration)
        guard let status else {
            throw LoginFlowError.localAPI(
                "AWG staged but the restarted backend is not running native mode yet. The change was not accepted."
            )
        }
        applyTransportStatus(status)
        let reloaded = await loadLocalAwgStatusOnce(
            showMessages: false,
            clientOverride: client,
            operationGeneration: operationGeneration
        )
        try requireCurrentAwgOperation(operationGeneration)
        guard reloaded else {
            throw LoginFlowError.localAPI(
                "AWG applied but the backend did not report the reloaded profile. The change was not accepted."
            )
        }
        guard (currentAwgConfig ?? .empty).matchesEffectiveConfiguration(expected) else {
            throw LoginFlowError.localAPI(
                "AWG state after restart does not match the applied profile. The change was not accepted."
            )
        }
    }

    /// Waits until the VPN reports an actually-stopped state within a bounded
    /// timeout. `.disconnecting` is not accepted; returns false if the previous
    /// tunnel has not fully stopped so the caller can refuse to start a new one.
    private func waitForTunnelFullyStopped(_ vpn: VPNManager, timeout: TimeInterval = 6.0) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if vpn.updateStatusFromConnection().isFullyStopped { return true }
            try? await Task.sleep(nanoseconds: 200_000_000)
        } while Date() < deadline
        return vpn.updateStatusFromConnection().isFullyStopped
    }

    // MARK: - AWG Helpers

    private func beginAwgOperation() -> UInt64 {
        let generation = awgOperationCoordinator.begin()
        isAwgOperationInProgress = true
        return generation
    }

    private func isCurrentAwgOperation(_ generation: UInt64) -> Bool {
        awgOperationCoordinator.isCurrent(generation)
    }

    private func requireCurrentAwgOperation(_ generation: UInt64) throws {
        guard isCurrentAwgOperation(generation) else { throw CancellationError() }
    }

    private func finishAwgOperation(_ generation: UInt64) {
        guard let shouldRefresh = awgOperationCoordinator.finish(generation) else { return }
        isAwgOperationInProgress = false
        guard shouldRefresh else { return }
        if !peers.isEmpty {
            refreshAwgStatus(showMessages: false, force: true)
        }
    }

      private func ensureBackendReadyForAwgSync() async throws -> (client: LocalAPIClient, vpn: VPNManager?) {
          if usesVPNPermission {
              let vpn = try await ensureVPNBackendReadyForAwgSync()
              return (.vpn(vpn), vpn)
          }

          lastError = nil
          awgStatusMessage = "Preparing app network for AWG sync..."

          try await ensureAppBackendReadyForControlPlane()
          try await LocalAPIClient.login(loginBackend).setWantRunning(true)
          if let runningError = await waitForAppBackendRunning(requireNetMap: true) {
              throw VPNError.backendNotReady(runningError)
          }
          await fetchCurrentProfileFromLoginBackend()
          return (.login(loginBackend), nil)
      }

      private func refreshBackendForAwgConfig() async -> Bool {
          if usesVPNPermission {
              return await autoReconnectForAwgConfig()
          }
          return await restartAppBackendForAwgConfig()
      }

      private func restartAppBackendForAwgConfig() async -> Bool {
          awgStatusMessage = "AWG config applied, restarting app network..."
          loginBackend.stop()

          do {
              try await ensureAppBackendReadyForControlPlane()
              try await LocalAPIClient.login(loginBackend).setWantRunning(true)
              if let runningError = await waitForAppBackendRunning(requireNetMap: true) {
                  throw VPNError.backendNotReady(runningError)
              }
              await fetchCurrentProfileFromLoginBackend()
              return true
          } catch {
              awgStatusMessage = "AWG config applied but app network restart failed: \(error.localizedDescription)"
              return false
          }
      }

    private func autoReconnectForAwgConfig() async -> Bool {
        guard let vpn = vpnManager else { return false }
        let wasAwgOperationInProgress = isAwgOperationInProgress
        isAwgOperationInProgress = true
        defer {
            if !wasAwgOperationInProgress {
                isAwgOperationInProgress = false
            }
        }

        await vpn.prepareToDisconnect()
        vpn.disconnect()

        // Wait for the previous tunnel to *actually* stop (.disconnected /
        // .invalid). Never start a new tunnel owner while the old one is still
        // active or merely disconnecting; fail with a bounded path instead.
        guard await waitForTunnelFullyStopped(vpn) else {
            awgStatusMessage = "AWG config applied but the previous tunnel did not stop; it was not restarted."
            return false
        }

        do {
            try await connectVPNAndSetWantRunningWithRetry(vpn)
            await refreshTunnelStatus()
            return true
        } catch {
            awgStatusMessage = "AWG config applied but VPN restart failed: \(error.localizedDescription)"
            return false
        }
    }

    private func ensureVPNBackendReadyForAwgSync() async throws -> VPNManager {
        guard let vpn = vpnManager else {
            throw LoginFlowError.localAPI("VPN manager not available")
        }

        lastError = nil
        awgStatusMessage = "Preparing VPN for AWG sync..."
        loginBackend.stop()

        let wasTunnelActive = vpn.isTunnelActive
        let ownsConnectIntent = !wasTunnelActive && pendingWantRunning == nil
        if ownsConnectIntent {
            pendingWantRunning = true
            updateCachedPrefs(wantRunning: true)
            ipnState = .starting
            sharedDefaults?.set(IpnState.starting.rawValue, forKey: IPCConstants.keyIPNState)
            sharedDefaults?.removeObject(forKey: IPCConstants.keyLastError)
        }
        defer {
            if ownsConnectIntent {
                pendingWantRunning = nil
            }
        }

        do {
            awgStatusMessage = "Waiting for VPN network map..."
            try await connectVPNAndSetWantRunningWithRetry(vpn, requireNetMap: true)
        } catch {
            if !wasTunnelActive {
                await cleanupVPNStartFailure(vpn, error: error)
            }
            throw error
        }
        _ = await vpn.refreshStatus()
        await refreshTunnelStatus()
        return vpn
    }

    private func waitForPeerReachableForAwgSync(_ client: LocalAPIClient, vpn: VPNManager?, peer: PeerNode) async -> String? {
        guard let ip = peer.primaryIPv4Address else { return nil }

        let deadline = Date().addingTimeInterval(30)
        var lastPingError = "peer did not respond"

        while Date() < deadline {
            if let vpn {
                switch vpn.updateStatusFromConnection() {
                case .disconnected, .invalid:
                    return "VPN tunnel stopped before AWG sync could reach peer"
                case .disconnecting:
                    return "VPN tunnel is disconnecting before AWG sync could reach peer"
                default:
                    break
                }
            }

            do {
                let response = try await client.ping(ip: ip, timeout: 5000)
                if response.Err?.isEmpty ?? true {
                    return nil
                }
                lastPingError = response.Err ?? "peer did not respond"
            } catch {
                lastPingError = error.localizedDescription
            }

            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }

        return "Peer \(peer.displayName) is not reachable for AWG sync yet: \(lastPingError)"
    }

    private func peerKeyCandidates(_ value: String?) -> [String] {
        guard let value, !value.isEmpty else { return [] }
        let trimmed = value.trimmingCharacters(in: .whitespaces)
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
        let short = trimmed.components(separatedBy: ".").first ?? trimmed
        return uniqueAwgKeys([
            trimmed,
            trimmed.lowercased(),
            short,
            short.lowercased(),
        ])
    }

    private func awgKeyCandidates(_ value: String?) -> [String] {
        guard let value = value, !value.isEmpty else { return [] }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let withoutPrefix = trimmed.hasPrefix("nodekey:") ? String(trimmed.dropFirst("nodekey:".count)) : trimmed
        let withoutBrackets = withoutPrefix.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        var candidates = [trimmed, trimmed.lowercased(), withoutPrefix, withoutPrefix.lowercased(), withoutBrackets, withoutBrackets.lowercased()]
        if withoutBrackets.count >= 5 {
            let short = String(withoutBrackets.prefix(5))
            candidates.append(short)
            candidates.append(short.lowercased())
            candidates.append("[\(short)]")
            candidates.append("[\(short.lowercased())]")
        }
        return uniqueAwgKeys(candidates)
    }

    private func uniqueAwgKeys(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.compactMap { value in
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { return nil }
            return trimmed
        }
    }

    private func awgData(for peer: PeerNode) -> AwgPeerResult? {
        let candidates = awgKeyCandidates(peer.nodeKey)
            + peerKeyCandidates(peer.hostname)
            + peerKeyCandidates(peer.displayName)
            + peerKeyCandidates(peer.normalizedHostname)
            + peerKeyCandidates(peer.computedName)
            + peerKeyCandidates(peer.hostinfoHostname)
        let expectedNodeKey = canonicalAwgNodeKey(peer.nodeKey)
        if expectedNodeKey == nil {
            let matchingPeerIDs = Set(peers.compactMap { candidate -> String? in
                candidate.normalizedHostname == peer.normalizedHostname ? candidate.id : nil
            })
            guard matchingPeerIDs.count <= 1 else {
                // A keyless peer cannot safely consume hostname-indexed data
                // when multiple nodes share that hostname. This prevents a
                // misleading AWG badge/error even though sync itself is also
                // protected by fullNodeKeyForAwgSync.
                return nil
            }
        }
        return candidates.lazy.compactMap { self.awgPeersData[$0] }.first { result in
            guard let expectedNodeKey else { return true }
            return canonicalAwgNodeKey(result.nodeKey) == expectedNodeKey
        }
    }

    func fullNodeKeyForAwgSync(peer: PeerNode, peerData: AwgPeerResult?) -> String? {
        let targetKey = peer.normalizedHostname
        if let peerNodeKey = typedAwgNodeKey(peer.nodeKey) {
            // The key attached to the selected peer is authoritative even if
            // another node happens to reuse its hostname.
            return peerNodeKey
        }

        let discoveredNodeKey = typedAwgNodeKey(peerData?.nodeKey)
        if let selectedRawKey = rawAwgNodeKey(peer.nodeKey) {
            // Older netmaps may expose the selected node as raw 64-hex while
            // LocalAPI requires the typed nodekey: form. Only accept a typed
            // discovery result when it represents that exact same key.
            guard let discoveredNodeKey,
                  rawAwgNodeKey(discoveredNodeKey) == selectedRawKey else {
                return nil
            }
            return discoveredNodeKey
        }

        // Hostname matching is legacy compatibility only. Never choose the
        // first match when duplicate hostnames exist; that can sync a config
        // from the wrong node after a key rotation or profile switch.
        let matchingPeerIDs = Set(peers.compactMap { candidate -> String? in
            candidate.normalizedHostname == targetKey ? candidate.id : nil
        })
        guard matchingPeerIDs.count <= 1 else {
            return nil
        }

        if let discoveredNodeKey {
            return discoveredNodeKey
        }

        let hostnameCandidates = Set(peers.compactMap { candidate -> String? in
            guard candidate.normalizedHostname == targetKey else { return nil }
            return typedAwgNodeKey(candidate.nodeKey)
        })
        return hostnameCandidates.count == 1 ? hostnameCandidates.first : nil
    }

    private func typedAwgNodeKey(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("nodekey:") else { return nil }
        let rawKey = String(trimmed.dropFirst("nodekey:".count))
        guard isFullAwgNodeKeyHex(rawKey) else { return nil }
        return "nodekey:\(rawKey.lowercased())"
    }

    private func rawAwgNodeKey(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawKey = trimmed.hasPrefix("nodekey:")
            ? String(trimmed.dropFirst("nodekey:".count))
            : trimmed
        guard isFullAwgNodeKeyHex(rawKey) else { return nil }
        return rawKey.lowercased()
    }

    private func isFullAwgNodeKeyHex(_ value: String) -> Bool {
        let hexadecimalDigits = CharacterSet(charactersIn: "0123456789abcdefABCDEF")
        return value.count == 64 &&
            value.unicodeScalars.allSatisfy { hexadecimalDigits.contains($0) }
    }

    private func preferredAwgPeer(existing: AwgPeerResult?, new: AwgPeerResult) -> AwgPeerResult {
        guard let existing = existing else { return new }
        if new.hasAwgConfig && !existing.hasAwgConfig {
            return new
        }
        if existing.lookupError != nil && new.lookupError == nil {
            return new
        }
        return existing
    }

    private func mergeAwgPeerStatus(dataMap: [String: AwgPeerResult]) {
        for (key, peer) in dataMap {
            let existing = awgPeersData[key]
            if peer.lookupError == nil || existing == nil || existing?.lookupError != nil {
                awgPeersData[key] = peer
            }
            if peer.lookupError == nil {
                awgPeersStatus[key] = peer.hasAwgConfig
            } else if awgPeersStatus[key] == nil {
                awgPeersStatus[key] = false
            }
        }
    }

    func pruneAwgPeerCache(to currentNodeKeys: Set<String>) {
        awgPeersData = awgPeersData.filter { _, result in
            guard let nodeKey = canonicalAwgNodeKey(result.nodeKey) else { return false }
            return currentNodeKeys.contains(nodeKey)
        }
        awgPeersStatus = awgPeersData.mapValues(\.hasAwgConfig)
    }

    func awgPeerRefreshFingerprint() -> Set<String> {
        Set(peers.map { peer in
            let nodeKey = canonicalAwgNodeKey(peer.nodeKey) ?? ""
            return "\(peer.id)\u{1F}\(nodeKey)\u{1F}\(peer.online)"
        })
    }

    private func canonicalAwgNodeKey(_ value: String?) -> String? {
        guard let value else { return nil }
        var normalized = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if normalized.hasPrefix("nodekey:") {
            normalized.removeFirst("nodekey:".count)
        }
        normalized = normalized.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        return normalized.isEmpty ? nil : normalized
    }

    private func parseAwgApplyError(_ message: String, hostname: String) -> String {
        if message.contains("405") || message.contains("only POST allowed") {
            return "Request method error"
        } else if message.contains("403") || message.contains("access denied") {
            return "Access denied"
        } else if message.contains("404") || message.contains("peer not found") {
            return "Peer \(hostname) not found or offline"
        } else if message.contains("409") || message.contains("no Amnezia-WG config") {
            return "Peer \(hostname) has no AWG config"
        } else if message.contains("422") || message.contains("invalid Amnezia-WG config") {
            return "Peer \(hostname) returned an invalid AWG v2/v3 config"
        } else if message.contains("not reachable for AWG sync yet") {
            return "Peer \(hostname) is not reachable yet, please retry after VPN stabilizes"
        } else if message.contains("VPN tunnel stopped before AWG sync") || message.contains("disconnecting before AWG sync") {
            return "VPN disconnected before AWG sync completed"
        } else if message.contains("500") {
            if message.contains("no netmap available") {
                return "Network map unavailable"
            } else if message.contains("failed to fetch config") {
                return "Cannot fetch config from peer"
            } else if message.contains("failed to apply config") {
                return "Config apply failed"
            }
            return "Server error: \(message)"
        } else if message.contains("timeout") || message.contains("Timeout") {
            return "Operation timeout, please retry"
        }
        return "AWG config apply failed: \(message)"
    }

    // MARK: - Exit Node
    // Note: iOS does not support running AS an exit node (only using exit nodes).

    /// Set the exit node to use for routing traffic.
    func setExitNode(_ peer: PeerNode) {
        guard !isBackendTransitionInProgress else { return }

        let previousPrefs = prefs
        let targetID = peer.id
        isUpdatingExitNode = true
        pendingExitNodeID = targetID
        updateCachedPrefs(exitNodeID: targetID, routeAll: true)
        lastError = nil
        sharedDefaults?.removeObject(forKey: IPCConstants.keyLastError)

        Task {
            defer {
                isUpdatingExitNode = false
                pendingExitNodeID = nil
            }

            do {
                let (client, usesSystemTunnel) = try await ensureBackendRunningForExitNode()
                try await client.setExitNode(id: targetID)
                _ = try await waitForPrefs(client, description: "exit node selection") { prefs in
                    (prefs.ExitNodeID ?? "") == targetID && prefs.RouteAll == true
                }
                if usesSystemTunnel {
                    try await waitForTunnelDefaultRoute(enabled: true)
                }
                lastError = nil
            } catch {
                prefs = previousPrefs
                lastError = "Failed to set exit node: \(error.localizedDescription)"
            }
        }
    }

    /// Clear the current exit node (stop using any exit node).
    func clearExitNode() {
        guard !isBackendTransitionInProgress else { return }

        let previousPrefs = prefs
        isUpdatingExitNode = true
        pendingExitNodeID = ""
        updateCachedPrefs(exitNodeID: "", routeAll: false)
        lastError = nil
        sharedDefaults?.removeObject(forKey: IPCConstants.keyLastError)

        Task {
            defer {
                isUpdatingExitNode = false
                pendingExitNodeID = nil
            }

            do {
                let (client, usesSystemTunnel) = try await ensureBackendRunningForExitNode()
                try await client.setExitNode(id: "")
                _ = try await waitForPrefs(client, description: "exit node clearing") { prefs in
                    (prefs.ExitNodeID ?? "").isEmpty && prefs.RouteAll != true
                }
                if usesSystemTunnel {
                    try await waitForTunnelDefaultRoute(enabled: false)
                }
                lastError = nil
            } catch {
                prefs = previousPrefs
                lastError = "Failed to clear exit node: \(error.localizedDescription)"
            }
        }
    }

    /// Set allow LAN access when using exit node.
    func setExitNodeAllowLANAccess(_ allow: Bool) {
        guard !isBackendTransitionInProgress else { return }

        let previousPrefs = prefs
        isUpdatingExitNode = true
        pendingExitNodeAllowLANAccess = allow
        updateCachedPrefs(exitNodeAllowLANAccess: allow)
        lastError = nil
        sharedDefaults?.removeObject(forKey: IPCConstants.keyLastError)

        Task {
            defer {
                isUpdatingExitNode = false
                pendingExitNodeAllowLANAccess = nil
            }

            do {
                let (client, _) = try await ensureBackendRunningForExitNode()
                try await client.setExitNodeAllowLANAccess(allow)
                _ = try await waitForPrefs(client, description: "exit node LAN access") { prefs in
                    (prefs.ExitNodeAllowLANAccess ?? false) == allow
                }
                lastError = nil
            } catch {
                prefs = previousPrefs
                lastError = "Failed to update LAN access setting: \(error.localizedDescription)"
            }
        }
    }

    private func ensureBackendRunningForExitNode() async throws -> (client: LocalAPIClient, usesSystemTunnel: Bool) {
        if usesVPNPermission {
            let vpn = try await ensureVPNBackendRunningForExitNode()
            return (.vpn(vpn), true)
        }

        try await ensureAppBackendReadyForControlPlane()
        try await LocalAPIClient.login(loginBackend).setWantRunning(true)
        if let runningError = await waitForAppBackendRunning(requireNetMap: true) {
            throw VPNError.backendNotReady(runningError)
        }
        await fetchCurrentProfileFromLoginBackend()
        return (.login(loginBackend), false)
    }

    private func ensureVPNBackendRunningForExitNode() async throws -> VPNManager {
        guard let vpn = vpnManager else {
            throw LoginFlowError.localAPI("VPN manager not available")
        }

        loginBackend.stop()
        try await vpn.connectTunnel()
        if let readinessError = await waitForBackendReady(vpn) {
            throw VPNError.backendNotReady(readinessError)
        }
        if let runningError = await waitForBackendRunning(vpn) {
            throw VPNError.backendNotReady(runningError)
        }
        await refreshTunnelStatus()
        return vpn
    }

    private func waitForPrefs(
        _ client: LocalAPIClient,
        description: String,
        matches: (IpnPrefs) -> Bool
    ) async throws -> IpnPrefs {
        var lastPrefsError: String?

        for _ in 0..<30 {
            do {
                let currentPrefs = try await client.ipnPrefs(timeout: 1000)
                prefs = currentPrefs
                if matches(currentPrefs) {
                    return currentPrefs
                }
            } catch {
                lastPrefsError = error.localizedDescription
            }

            try? await Task.sleep(nanoseconds: 250_000_000)
        }

        if let lastPrefsError {
            throw LoginFlowError.localAPI("Timed out waiting for \(description): \(lastPrefsError)")
        }
        throw LoginFlowError.localAPI("Timed out waiting for \(description)")
    }

    private func waitForTunnelDefaultRoute(enabled: Bool) async throws {
        guard let defaults = sharedDefaults else {
            throw LoginFlowError.localAPI("App Group state is not available")
        }

        for _ in 0..<40 {
            defaults.synchronize()
            if defaults.bool(forKey: IPCConstants.keyTunnelHasDefaultRoute) == enabled {
                return
            }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }

        throw LoginFlowError.localAPI(enabled
            ? "Default route did not become active"
            : "Default route did not clear")
    }

    // Note: setRunAsExitNode removed - iOS does not support advertising as an exit node.
}
