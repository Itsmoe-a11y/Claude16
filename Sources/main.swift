import Foundation
import GeckoView

final class ClaudeGeckoJITCoordinator {
    static let shared = ClaudeGeckoJITCoordinator()

    private let jitQueue = DispatchQueue(
        label: "dev.moe.claude16.gecko.jit",
        qos: .userInteractive
    )
    private var attachedPIDs: Set<Int32> = []
    private var observer: NSObjectProtocol?

    private init() {}

    func start() {
        guard observer == nil else { return }
        observer = NotificationCenter.default.addObserver(
            forName: Notification.Name("GeckoRuntime.ChildProcessDidStart"),
            object: nil,
            queue: nil
        ) { [weak self] notification in
            self?.handleChildProcessStart(notification)
        }
    }

    private func handleChildProcessStart(_ notification: Notification) {
        guard let userInfo = notification.userInfo,
              let pidNumber = userInfo["pid"] as? NSNumber,
              let processType = userInfo["processType"] as? String
        else {
            return
        }

        let pid = pidNumber.int32Value
        guard pid > 0 else { return }

        let normalizedType = processType.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let osVersion = ProcessInfo.processInfo.operatingSystemVersion
        let runtimeInfo = JITRuntimeInfo(
            hasTXMSupport: 0,
            deviceOSVersion: DeviceOSVersion(
                majorVersion: Int32(osVersion.majorVersion),
                minorVersion: Int32(osVersion.minorVersion),
                patchVersion: Int32(osVersion.patchVersion)
            )
        )

        // Non-tab children (gpu/socket/rdd) or jailed installs without no-sandbox
        // must report JIT disabled immediately so Gecko does not stall waiting for JIT.
        guard normalizedType == "tab",
              getEntitlementValue("com.apple.private.security.no-sandbox"),
              let helperPath = Self.ptraceHelperPath()
        else {
            ReportJITStatusForChild(pid, false, runtimeInfo)
            return
        }

        jitQueue.async {
            if self.attachedPIDs.contains(pid) {
                return
            }
            self.attachedPIDs.insert(pid)
            let exitCode = spawnRoot(helperPath, [String(pid)])
            ReportJITStatusForChild(pid, exitCode == 0, runtimeInfo)
        }
    }

    private static func ptraceHelperPath() -> String? {
        if let auxiliaryURL = Bundle.main.url(forAuxiliaryExecutable: "jb_ptrace_jit"),
           FileManager.default.isExecutableFile(atPath: auxiliaryURL.path) {
            return auxiliaryURL.path
        }
        let directPath = Bundle.main.bundleURL.appendingPathComponent("jb_ptrace_jit").path
        if FileManager.default.isExecutableFile(atPath: directPath) {
            return directPath
        }
        if let resourcePath = Bundle.main.resourceURL?.appendingPathComponent("jb_ptrace_jit").path,
           FileManager.default.isExecutableFile(atPath: resourcePath) {
            return resourcePath
        }
        return nil
    }
}

ClaudeGeckoJITCoordinator.shared.start()
let geckoMajorVersion = GeckoRuntime.version
    .split(whereSeparator: { !$0.isNumber })
    .first
    .map(String.init) ?? "161"
let defaultMobileUserAgent = "Mozilla/5.0 (Android 15; Mobile; rv:\(geckoMajorVersion).0) Gecko/\(geckoMajorVersion).0 Firefox/\(geckoMajorVersion).0"

GeckoRuntime.setDefaultPrefs([
    "xpinstall.signatures.required": false,
    "general.useragent.override": defaultMobileUserAgent,
    "general.platform.override": "Linux armv81",
    "general.appversion.override": "5.0 (Android 15)",
    "general.oscpu.override": "Linux armv81",
    "privacy.resistFingerprinting": false,
    "dom.webdriver.enabled": false
])
GeckoRuntime.main(argc: CommandLine.argc, argv: CommandLine.unsafeArgv)
