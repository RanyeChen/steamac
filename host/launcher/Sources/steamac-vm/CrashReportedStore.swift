import Foundation

/// Fingerprints reported recently, shared by both processes
/// (~/Library/Caches/es.fxgam.steamac/sentry/reported.json).
enum ReportedStore {
    private static let lock = NSLock()
    private static var path: String {
        NSHomeDirectory() + "/Library/Caches/" + LauncherSettings.defaultDomain + "/sentry/reported.json"
    }

    /// Source-less pipeline reports may be enriched once, without changing their Sentry fingerprint.
    static func claimInProcess(_ fingerprint: String, hasSource: Bool, seen: inout [String: Bool]) -> Bool {
        if let previous = seen[fingerprint], previous || !hasSource { return false }
        seen[fingerprint] = hasSource
        return true
    }

    /// True (and recorded) unless the fingerprint was reported within `quietPeriod`.
    static func claim(_ fingerprint: String, quietPeriod: TimeInterval, hasSource: Bool = false,
                      at storePath: String? = nil, now: TimeInterval = Date().timeIntervalSince1970) -> Bool {
        guard quietPeriod > 0 else { return true }
        lock.lock()
        defer { lock.unlock() }
        let path = storePath ?? Self.path
        var seen = (FileManager.default.contents(atPath: path)
            .flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Double]) ?? [:]
        let sourceKey = "msl-source|" + fingerprint
        let permanentKey = "permanent|" + fingerprint
        if seen[permanentKey] != nil { return false }
        if let last = seen[hasSource ? sourceKey : fingerprint], now - last < quietPeriod { return false }
        seen = seen.filter { $0.key.hasPrefix("permanent|") || now - $0.value < 60 * 86400 }
        if seen.count > 2000 {
            let permanent = seen.filter { $0.key.hasPrefix("permanent|") }
            let recent = seen.filter { !$0.key.hasPrefix("permanent|") }
                .sorted { $0.value > $1.value }.prefix(max(0, 2000 - permanent.count))
            seen = permanent
            for (key, value) in recent { seen[key] = value }
        }
        if quietPeriod.isInfinite {
            seen[permanentKey] = now
        } else {
            seen[fingerprint] = now
            if hasSource { seen[sourceKey] = now }
        }
        try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        if let data = try? JSONSerialization.data(withJSONObject: seen) {
            try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
        }
        return true
    }
}
