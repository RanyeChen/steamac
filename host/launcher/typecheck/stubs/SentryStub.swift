// 仅用于本地类型检查的最小 Sentry 桩模块（不参与构建，不进仓库）。
// 只声明 launcher 实际用到的符号，签名按调用点推断。
import Foundation

public enum SentryLevel: Int {
    case debug, info, warning, error, fatal
}

public struct SentryId {
    public let sentryIdString: String
    public init() { sentryIdString = "" }
    public init(uuidString: String) { sentryIdString = uuidString }
}

public final class SentryMessage {
    public var formatted: String
    public init(formatted: String) { self.formatted = formatted }
}

public final class SentryFrame {
    public var fileName: String?
    public var function: String?
    public var symbolAddress: String?
    public var instructionAddress: String?
    public var lineNumber: NSNumber?
    public var columnNumber: NSNumber?
    public var imageAddress: String?
    public var inApp: NSNumber?
    public var platform: String?
    public var `package`: String?
}

public final class SentryStacktrace {
    public var frames: [SentryFrame] = []
}

public final class MechanismMeta {
    public var signal: [String: Any]?
    public var machException: [String: Any]?
    public var errno: [String: Any]?
}

public final class Mechanism {
    public var type: String?
    public var desc: String?
    public var handled: NSNumber?
    public var meta: MechanismMeta?
    public init(type: String) { self.type = type }
}

public final class Exception {
    public var type: String?
    public var value: String?
    public var mechanism: Mechanism?
    public var stacktrace: SentryStacktrace?
    public init(value: String, type: String) {
        self.value = value
        self.type = type
    }
}

public final class Thread {
    public var name: String?
    public var stacktrace: SentryStacktrace?
    public var current: NSNumber?
    public var crashed: NSNumber?
}

public final class DebugMeta {
    public var codeFile: String?
    public var debugId: String?
    public var imageAddress: String?
    public var imageSize: NSNumber?
    public var uuid: String?
}

public final class User {
    public init(userId: String? = nil) { self.userId = userId }
    public var userId: String?
    public var ipAddress: String?
    public var username: String?
    public var email: String?
    public var name: String?
}

public final class Event {
    public var message: SentryMessage?
    public var level: SentryLevel
    public var fingerprint: [String]?
    public var extra: [String: Any]?
    public var tags: [String: String]?
    public var exceptions: [Exception]?
    public var threads: [Thread]?
    public var debugMeta: [DebugMeta]?
    public var breadcrumbs: [Breadcrumb]?
    public var context: [String: [String: Any]]?
    public var stacktrace: SentryStacktrace?
    public var transaction: String?
    public var environment: String?
    public var releaseName: String?
    public var serverName: String?
    public var user: User?
    public init(level: SentryLevel) { self.level = level }
}

public final class Breadcrumb {
    public var category: String?
    public var message: String?
    public var level: SentryLevel
    public var data: [String: Any]?
    public init(level: SentryLevel = .info, category: String? = nil) {
        self.level = level
        self.category = category
    }
}

public final class Attachment {
    public var filename: String
    public var data: Data
    public var contentType: String?
    public init(data: Data, filename: String, contentType: String? = nil) {
        self.data = data
        self.filename = filename
        self.contentType = contentType
    }
}

public final class Scope {
    public func setTags(_ tags: [String: String]) {}
    public func setUser(_ user: User) {}
    public func setTag(value: String, key: String) {}
    public func removeTag(key: String) {}
    public func setExtra(value: Any, key: String) {}
    public func addAttachment(_ attachment: Attachment) {}
    public func clearBreadcrumbs() {}
    public func setContext(value: [String: Any], key: String) {}
}

public final class SentryOptions {
    public var dsn: String?
    public var releaseName: String?
    public var environment: String?
    public var debug: Bool = false
    public var cacheDirectoryPath: String?
    public var enableCrashHandler: Bool = true
    public var enableUncaughtExceptionHandler: Bool = true
    public var enableSigtermReporting: Bool = false
    public var enableUncaughtNSExceptionReporting: Bool = false
    public var enableAutoSessionTracking: Bool = false
    public var enableSwizzling: Bool = false
    public var enableNetworkBreadcrumbs: Bool = false
    public var enableNetworkTracking: Bool = false
    public var enableCaptureFailedRequests: Bool = false
    public var enableAutoPerformanceTracing: Bool = false
    public var enableMetricKit: Bool = false
    public var sendClientReports: Bool = false
    public var processInfo: [String: Any] = [:]

    public var enableAutoBreadcrumbTracking: Bool = false
    public var enableFileIOTracing: Bool = false
    public var enableCoreDataTracing: Bool = false
    public var enableWatchdogTerminationTracking: Bool = false
    public var enableAppHangTracking: Bool = false
    public var attachStacktrace: Bool = true
    public var sendDefaultPii: Bool = false
    public var maxBreadcrumbs: Int = 0
    public var beforeSend: ((Event) -> Event?)?
    public var initialScope: ((Scope) -> Scope)?
    public var beforeBreadcrumb: ((Breadcrumb) -> Breadcrumb?)?
}

public struct SentrySdkInfo {
    public var name: String = "sentry.cocoa"
    public var versionString: String = "9.30.0"
}

public enum SentryFeedbackSource { case custom, crashError, event }

public final class SentryFeedback {
    public init(message: String, name: String?, email: String?, source: SentryFeedbackSource, associatedEventId: SentryId?) {}
    public func serialize() -> [String: Any] { [:] }
}

public struct SentryInternalRef { public var sdk = SentrySdkInfo() }

public enum SentrySDK {
    public static let `internal` = SentryInternalRef()
    public static func start(configureOptions: @escaping (SentryOptions) -> Void) {}
    public static func close() {}
    @discardableResult public static func flush(timeout: TimeInterval) -> Bool { true }
    public static func configureScope(_ callback: @escaping (Scope) -> Void) {}
    public static func addBreadcrumb(_ breadcrumb: Breadcrumb) {}
    public static func capture(event: Event) -> SentryId { SentryId() }
    public static func capture(event: Event, withScope: @escaping (Scope) -> Void) -> SentryId { SentryId() }
    public static func capture(message: String) -> SentryId { SentryId() }
}
