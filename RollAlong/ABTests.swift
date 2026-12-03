import Foundation

// ===========================================================================
// A/B tests (1.1): the plain rules, no UI and no network, so they can be
// unit tested.
//
// A test changes ONE existing game setting for a share of players.  The owner
// starts, stops and adjusts it in the `ab_tests` table (docs/analytics/
// ab-tests.sql); the game reads that table at launch and uses it from the
// next launch (`ABTestStore`).
//
// ASSIGNMENT
//   A player's variant is worked out on the phone from the install ID and
//   the test: hash("<install id>:<test key>:<test version>") gives a bucket
//   from 0 to 9,999, and the variants' weights split the buckets in order.
//   No server call, nothing stored, the same answer every launch.  The
//   install ID is a random number kept in the Keychain, so the variant
//   usually survives a reinstall (`AnalyticsClient`).
//   • The variant listed FIRST takes the lowest buckets.  Raising its
//     weight (a ramp, e.g. 10 % → 50 %) only moves other players into it;
//     nobody already in it leaves.  So list a variant you may ramp up first.
//   • A new test version reshuffles everyone.
//
// SAFETY
//   Each setting a test may change has a safe range (`ABTestKey.allowedRange`).
//   A value outside it, a stopped test, a test for a newer app version, or
//   anything that does not parse, all mean: the normal game.
// ===========================================================================

/// The settings a test may change.  One case per setting the game reads.
enum ABTestKey: String, CaseIterable {
    /// How long the marble takes to sink into a pit before the Oops screen,
    /// in seconds.  Normal game: 0.5.
    case pitFallSeconds = "pit_fall_seconds"

    /// The values a test may set.  Anything outside is ignored.
    var allowedRange: ClosedRange<Double> {
        switch self {
        case .pitFallSeconds: return 0.2...1.5
        }
    }
}

/// One variant of a test: its name, its share of players (weights are
/// relative), and the value it gives the setting.
struct ABVariant: Codable, Equatable {
    let name: String
    let weight: Int
    let value: Double
}

/// One row of the `ab_tests` table.
struct ABTestDefinition: Codable, Equatable {
    let key: String
    let status: String
    let version: Int
    let variants: [ABVariant]
    let minAppVersion: String?

    enum CodingKeys: String, CodingKey {
        case key, status, version, variants
        case minAppVersion = "min_app_version"
    }

    var isRunning: Bool { status == "running" }
}

/// What a player gets from a test.
struct ABAssignment: Equatable {
    let key: String
    let version: Int
    let variant: String
    let value: Double
    let bucket: Int
}

enum ABTests {
    static let buckets = 10_000

    /// A stable bucket, 0..<10,000, for this install and test.  FNV-1a, not
    /// Swift's `Hasher`, which changes every launch.
    static func bucket(installID: UUID, key: String, version: Int) -> Int {
        let text = "\(installID.uuidString.lowercased()):\(key):\(version)"
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return Int(hash % UInt64(buckets))
    }

    /// The variant whose share of buckets holds `bucket`, or nil when the
    /// weights add up to nothing.  Variants keep their listed order.
    static func variant(for bucket: Int, in variants: [ABVariant]) -> ABVariant? {
        let total = variants.reduce(0) { $0 + max(0, $1.weight) }
        guard total > 0 else { return nil }
        var start = 0
        for v in variants {
            let share = max(0, v.weight) * buckets / total
            if bucket < start + share { return v }
            start += share
        }
        // Rounding leaves the last few buckets: the last variant with weight.
        return variants.last { $0.weight > 0 }
    }

    /// What this install gets for `key`, or nil for the normal game.
    /// `forced` (debug builds only) names a variant to use instead.
    static func assignment(for key: ABTestKey, tests: [ABTestDefinition], installID: UUID,
                           appVersion: String, forced: String? = nil) -> ABAssignment? {
        guard let test = tests.first(where: { $0.key == key.rawValue }), test.isRunning else { return nil }
        if let min = test.minAppVersion, !isVersion(appVersion, atLeast: min) { return nil }
        let b = bucket(installID: installID, key: test.key, version: test.version)
        let chosen: ABVariant?
        if let forced, let v = test.variants.first(where: { $0.name == forced }) {
            chosen = v
        } else {
            chosen = variant(for: b, in: test.variants)
        }
        guard let v = chosen, v.value.isFinite, key.allowedRange.contains(v.value) else { return nil }
        return ABAssignment(key: test.key, version: test.version, variant: v.name, value: v.value, bucket: b)
    }

    /// Rows from the table, keeping only the ones that parse completely.
    static func decode(_ data: Data) -> [ABTestDefinition] {
        guard let rows = try? JSONSerialization.jsonObject(with: data) as? [Any] else { return [] }
        return rows.compactMap { row in
            guard let json = try? JSONSerialization.data(withJSONObject: row) else { return nil }
            return try? JSONDecoder().decode(ABTestDefinition.self, from: json)
        }
    }

    /// "1.10.0" is at least "1.9"; missing parts count as 0.
    static func isVersion(_ version: String, atLeast minimum: String) -> Bool {
        let a = version.split(separator: ".").map { Int($0) ?? 0 }
        let b = minimum.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(a.count, b.count) {
            let x = i < a.count ? a[i] : 0, y = i < b.count ? b[i] : 0
            if x != y { return x > y }
        }
        return true
    }
}
