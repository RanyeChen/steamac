import Foundation

/// The flag and environment variable that turn crash reporting off. They live here so the
/// command-line parser can name them without depending on the Sentry wrapper.
enum CrashReports {
    /// `STEAMAC_SENTRY=0` turns Sentry off for one run.
    static let disableEnv = "STEAMAC_SENTRY"
    /// `--no-crash-reports` is the command-line form of the same switch.
    static let noFlag = "--no-crash-reports"
}
