// 仅用于本地类型检查的最小 Sparkle 桩模块（不参与构建，不进仓库）。
import Foundation

@objc public protocol SPUUserDriver {}
@objc public protocol SPUUpdaterDelegate {}

public enum SPUUserUpdateChoice: Int {
    case dismiss, install, skip
}

public struct SPUUserUpdateStage: Equatable {
    public let raw: String
    public static let notDownloaded = SPUUserUpdateStage(raw: "notDownloaded")
    public static let downloading = SPUUserUpdateStage(raw: "downloading")
    public static let extracting = SPUUserUpdateStage(raw: "extracting")
    public static let readyToInstall = SPUUserUpdateStage(raw: "readyToInstall")
    public static let installing = SPUUserUpdateStage(raw: "installing")
}

public final class SPUUserUpdateState: NSObject {
    public var userInitiated: Bool = false
    public var stage: SPUUserUpdateStage = .notDownloaded
}

public final class SPUUpdatePermissionRequest: NSObject {
    public var feedURL: String = ""
}

public final class SPUDownloadData: NSObject {
    public var data: Data = Data()
    public var textEncodingName: String?
    public var mimeType: String?
}

public struct SPUUpdateCheck {
    public static let userInitiated = SPUUpdateCheck()
    public static let background = SPUUpdateCheck()
}

public struct SPUNoUpdateFoundReason: RawRepresentable, Equatable {
    public let rawValue: Int32
    public init(rawValue: Int32) { self.rawValue = rawValue }
    public static let unknown = SPUNoUpdateFoundReason(rawValue: 0)
    public static let newVersionNotFound = SPUNoUpdateFoundReason(rawValue: 1)
    public static let systemIsTooOld = SPUNoUpdateFoundReason(rawValue: 2)
    public static let systemIsTooNew = SPUNoUpdateFoundReason(rawValue: 3)
    public static let hardwareDoesNotSupportARM64 = SPUNoUpdateFoundReason(rawValue: 4)
}

public let SPUNoUpdateFoundReasonKey = "SPUNoUpdateFoundReasonKey"

public final class SUUpdatePermissionResponse: NSObject {
    public var automaticUpdateChecks: Bool = false
    public var sendSystemProfile: Bool = false
    public init(automaticUpdateChecks: Bool, sendSystemProfile: Bool) {
        self.automaticUpdateChecks = automaticUpdateChecks
        self.sendSystemProfile = sendSystemProfile
    }
}

public final class SUAppcastItem: NSObject {
    public var displayVersionString: String = ""
    public var versionString: String = ""
    public var dateString: String?
    public var itemDescription: String?
    public var itemDescriptionFormat: String?
    public var title: String?
    public var date: Date?
    public var fullReleaseNotesURL: URL?
    public var infoURL: URL?
    public var fileURL: URL?
}

public enum SUError: Int {
    case noUpdate = 0
    case noUpdateError = 1001
}

public let SUPublicEDKey = "SUPublicEDKey"
public let SUFeedURL = "SUFeedURL"
public let SUnderlyingErrorKey = "NSUnderlyingError"
public let SUSparkleErrorDomain = "SUSparkleErrorDomain"

public final class SPUUpdater: NSObject {
    public init(hostBundle: Bundle, applicationBundle: Bundle, userDriver: SPUUserDriver, delegate: SPUUpdaterDelegate?) {
        super.init()
    }
    public var automaticallyChecksForUpdates: Bool = false
    public var automaticallyDownloadsUpdates: Bool = false
    public var feedURL: URL?
    public var updateCheckInterval: TimeInterval = 0
    public func start() throws {}
    public func checkForUpdates() {}
    public func checkForUpdatesInBackground() {}
}
