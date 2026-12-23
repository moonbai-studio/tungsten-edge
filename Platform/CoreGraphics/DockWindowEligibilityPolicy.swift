import ApplicationServices
import AppKit
import CoreGraphics
import Foundation

struct DockWindowEligibilityPolicy {
    static let selfBundleIdentifier = "com.caye.macosdockcc.v2"

    enum Decision: Equatable {
        case keep
        case filter
    }

    enum Verdict: String, Equatable, CaseIterable {
        case eligible, selfApp, transparent
        case systemSurfaceBundle, systemSurfaceAppName, systemSurfaceExtension
        case systemSurfaceExecutable, systemSurfaceTitle
        case prohibitedPolicy, accessoryWithoutTitleOrTooSmall, emptyTitleNotStandardOrTooSmall
        case belowNormalLayer, feishuNotMainWindow, finderNotTrackable, notMainWindow
    }

    struct Candidate {
        let bundleIdentifier: String?
        let appName: String
        let title: String?
        let subrole: String?
        let bounds: CGRect?
        let alpha: Double?
        let activationPolicy: NSApplication.ActivationPolicy
        let executablePath: String?
    }

    func evaluate(_ candidate: Candidate) -> Decision {
        verdict(candidate) == .eligible ? .keep : .filter
    }

    func verdict(_ candidate: Candidate) -> Verdict {
        verdict(
            bundleIdentifier: candidate.bundleIdentifier,
            appName: candidate.appName,
            title: candidate.title,
            subrole: candidate.subrole,
            bounds: candidate.bounds,
            alpha: candidate.alpha,
            activationPolicy: candidate.activationPolicy,
            executableSurfaceVerdict: Self.executableSurfaceVerdict(candidate.executablePath)
        )
    }

    fileprivate func verdict(
        bundleIdentifier: String?, appName: String, title: String?, subrole: String?,
        bounds: CGRect?, alpha: Double?, activationPolicy: NSApplication.ActivationPolicy,
        executableSurfaceVerdict: @autoclosure () -> Verdict?
    ) -> Verdict {
        if bundleIdentifier == Self.selfBundleIdentifier {
            return .selfApp
        }

        if alpha == 0 {
            return .transparent
        }

        if FeishuBundleRules.isFeishu(bundleIdentifier: bundleIdentifier) {
            return .eligible
        }

        if let bundleIdentifier, filteredBundleIdentifiers.contains(bundleIdentifier) {
            return .systemSurfaceBundle
        }

        if filteredAppNames.contains(appName) {
            return .systemSurfaceAppName
        }

        if let rejection = executableSurfaceVerdict() { return rejection }

        if Self.matchesFilteredTitle(title) {
            return .systemSurfaceTitle
        }

        switch activationPolicy {
        case .prohibited:
            return .prohibitedPolicy
        case .accessory:
            guard hasTitle(title),
                  hasMinimumFrame(bounds) else {
                return .accessoryWithoutTitleOrTooSmall
            }
            return .eligible
        case .regular:
            if hasTitle(title) {
                return .eligible
            }
            guard subrole == (kAXStandardWindowSubrole as String),
                  hasMinimumFrame(bounds) else {
                return .emptyTitleNotStandardOrTooSmall
            }
            return .eligible
        @unknown default:
            return hasTitle(title) ? .eligible : .emptyTitleNotStandardOrTooSmall
        }
    }

    fileprivate static func executableSurfaceVerdict(_ executablePath: String?) -> Verdict? {
        guard let executablePath else { return nil }
        if executablePath.contains(".appex/") {
            return .systemSurfaceExtension
        }
        if filteredExecutablePathFragments.contains(where: { executablePath.contains($0) }) {
            return .systemSurfaceExecutable
        }
        return nil
    }

    static func matchesFilteredTitle(_ title: String?) -> Bool {
        guard let title else { return false }
        return filteredTitles.contains(title.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private func hasTitle(_ title: String?) -> Bool {
        guard let title else { return false }
        return title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
    }

    private func hasMinimumFrame(_ bounds: CGRect?) -> Bool {
        guard let bounds else { return false }
        return bounds.width >= 80 && bounds.height >= 40
    }

    private let filteredBundleIdentifiers: Set<String> = [
        "com.apple.notificationcenterui",
        "com.apple.controlcenter"
    ]

    private let filteredAppNames: Set<String> = [
        "Notification Center",
        "Control Center"
    ]

    private static let filteredTitles: Set<String> = [
        "Notification Center",
        "通知中心"
    ]

    private static let filteredExecutablePathFragments: [String] = [
        "ThemeWidgetControlViewService.xpc",
        "ChronoCore.framework/Support/chronod",
        "DockHelper.xpc",
        "com.apple.dock.extra.xpc",
        "ControlCenterHelper.xpc"
    ]
}

/// Production adapter for the inventory-first AppTracker path. Keeping the AX shape check and the
/// shared deny policy in one pure decision prevents incomplete metadata wiring from opening a seat.
struct AppTrackerWindowEligibility {
    struct Application {
        let bundleIdentifier: String?
        let appName: String
        let activationPolicy: NSApplication.ActivationPolicy
        fileprivate let executableSurfaceVerdict: DockWindowEligibilityPolicy.Verdict?

        init(
            bundleIdentifier: String?, appName: String,
            activationPolicy: NSApplication.ActivationPolicy, executablePath: String?
        ) {
            self.bundleIdentifier = bundleIdentifier
            self.appName = appName
            self.activationPolicy = activationPolicy
            self.executableSurfaceVerdict = DockWindowEligibilityPolicy.executableSurfaceVerdict(executablePath)
        }
    }

    private let policy = DockWindowEligibilityPolicy()

    func isEligible(
        title: String?,
        role: String?,
        subrole: String?,
        bounds: CGRect?,
        alpha: Double?,
        isMinimized: Bool,
        isBelowNormalLayer: Bool,
        application: Application
    ) -> Bool {
        verdict(title: title, role: role, subrole: subrole, bounds: bounds, alpha: alpha,
                isMinimized: isMinimized, isBelowNormalLayer: isBelowNormalLayer,
                application: application) == .eligible
    }

    func verdict(
        title: String?, role: String?, subrole: String?, bounds: CGRect?, alpha: Double?,
        isMinimized: Bool, isBelowNormalLayer: Bool, application: Application
    ) -> DockWindowEligibilityPolicy.Verdict {
        // Desktop-layer windows (widgets, wallpaper surfaces) are not windows the user switches
        // to. No default on the parameter: an omitted layer check must not compile.
        guard !isBelowNormalLayer else { return .belowNormalLayer }
        let verdict = policy.verdict(
            bundleIdentifier: application.bundleIdentifier,
            appName: application.appName,
            title: title,
            subrole: subrole,
            bounds: bounds,
            alpha: alpha,
            activationPolicy: application.activationPolicy,
            executableSurfaceVerdict: application.executableSurfaceVerdict
        )
        guard verdict == .eligible else { return verdict }

        if FeishuBundleRules.isFeishu(bundleIdentifier: application.bundleIdentifier) {
            return AXTaskbarWindowRules.isMainWindow(role: role, subrole: subrole, bounds: bounds)
                ? .eligible : .feishuNotMainWindow
        }

        if FinderWindowRules.isFinder(bundleIdentifier: application.bundleIdentifier) {
            return FinderWindowRules.isTrackable(
                title: title,
                role: role,
                subrole: subrole,
                bounds: bounds,
                isMinimized: isMinimized
            ) ? .eligible : .finderNotTrackable
        }

        return AXTaskbarWindowRules.isMainWindow(role: role, subrole: subrole, bounds: bounds)
            ? .eligible : .notMainWindow
    }
}

enum FeishuBundleRules {
    private static let bundleIdentifiers: Set<String> = [
        "com.electron.lark",
        "com.feishu.app",
        "com.bytedance.lark"
    ]

    static func isFeishu(bundleIdentifier: String?) -> Bool {
        guard let bundleIdentifier else { return false }
        return bundleIdentifiers.contains(bundleIdentifier)
    }
}

enum AXTaskbarWindowRules {
    enum Decision: Equatable {
        case mainWindow
        case unconfirmedMainWindow
        case rejected

        var isAccepted: Bool {
            self != .rejected
        }
    }

    static func decision(role: String?, subrole: String?, bounds: CGRect?) -> Decision {
        guard role == (kAXWindowRole as String) else { return .rejected }

        if subrole == (kAXStandardWindowSubrole as String) {
            return .mainWindow
        }

        guard subrole == nil, hasReasonableFrame(bounds) else {
            return .rejected
        }

        return .unconfirmedMainWindow
    }

    static func isMainWindow(role: String?, subrole: String?, bounds: CGRect?) -> Bool {
        decision(role: role, subrole: subrole, bounds: bounds).isAccepted
    }

    private static func hasReasonableFrame(_ bounds: CGRect?) -> Bool {
        guard let bounds else { return false }
        return bounds.width >= 80 && bounds.height >= 40
    }
}
