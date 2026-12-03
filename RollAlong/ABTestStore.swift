import Foundation

// ===========================================================================
// A/B tests (1.1): reading the `ab_tests` table and applying it.
//
//  • At launch the game uses the tests saved by the PREVIOUS launch, so a
//    test never starts, stops or changes in the middle of a run.
//  • In the background it reads the table (read-only, the app's public key)
//    and saves the rows for the next launch.  If the read fails, the saved
//    rows stay.  Nothing saved = no test = the normal game.
//  • The game asks `value(_:default:)` where it uses a setting.  When a test
//    changes what the player sees, the store sends ONE `ab_exposure` event
//    per test per session: the test, its version, the variant and its value.
//    Anonymous like every other event; no new information about the player.
//  • Unit tests never read the table and always get the normal game.
// ===========================================================================
final class ABTestStore: @unchecked Sendable {
    static let shared = ABTestStore()

    private static let projectURL = "https://mhwpcwauzvmtmuphtajs.supabase.co"
    private static let cacheKey = "ra_abTestsCache"
    private static let lastCheckKey = "ra_abTestsLastCheck"
    private static let forcedPrefix = "ra_abForced_"

    private let lock = NSLock()
    /// The tests in force for this launch (saved by the previous launch).
    let testsThisLaunch: [ABTestDefinition]
    /// Tests already reported as seen this session.
    private var exposed = Set<String>()

    private init() {
        if RuntimeEnvironment.isRunningTests {
            testsThisLaunch = []
        } else if let data = UserDefaults.standard.data(forKey: Self.cacheKey) {
            testsThisLaunch = ABTests.decode(data)
        } else {
            testsThisLaunch = []
        }
    }

    private var appVersion: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "0"
    }

    /// This install's place in a test, or nil for the normal game.
    func assignment(for key: ABTestKey) -> ABAssignment? {
        ABTests.assignment(for: key, tests: testsThisLaunch,
                           installID: AnalyticsClient.shared.installID,
                           appVersion: appVersion, forced: forcedVariant(for: key))
    }

    /// The value to use for `key`: the variant's when a test applies to this
    /// player, otherwise `normal`.  Call it only where the setting actually
    /// changes what the player sees: the first call per test per session
    /// records that the player saw their variant.
    func value(_ key: ABTestKey, default normal: Double) -> Double {
        guard let a = assignment(for: key) else { return normal }
        recordExposure(a)
        return a.value
    }

    private func recordExposure(_ a: ABAssignment) {
        lock.lock()
        let first = exposed.insert("\(a.key)#\(a.version)").inserted
        lock.unlock()
        guard first else { return }
        #if DEBUG
        debugLastExposure = "\(a.key) v\(a.version): \(a.variant) (\(a.value)) at \(Date().formatted(date: .omitted, time: .standard))"
        #endif
        AnalyticsClient.shared.track("ab_exposure", properties: [
            "test":         .string(a.key),
            "test_version": .int(a.version),
            "variant":      .string(a.variant),
            "value":        .double(a.value),
        ])
    }

    // MARK: Reading the table

    /// Read the table and save what it holds for the next launch.  Returns
    /// what happened, in plain words (kept for Settings > Debug).
    @discardableResult
    func refresh() async -> String {
        guard !RuntimeEnvironment.isRunningTests else { return "not checked during tests" }
        let outcome = await fetch()
        UserDefaults.standard.set(outcome, forKey: Self.lastCheckKey)
        return outcome
    }

    var lastCheck: String {
        UserDefaults.standard.string(forKey: Self.lastCheckKey) ?? "never checked"
    }

    private func fetch() async -> String {
        guard let url = URL(string: "\(Self.projectURL)/rest/v1/ab_tests?select=key,status,version,variants,min_app_version") else {
            return "bad address"
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 15
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.setValue(AnalyticsClient.publicKey, forHTTPHeaderField: "apikey")
        req.setValue("Bearer \(AnalyticsClient.publicKey)", forHTTPHeaderField: "Authorization")
        do {
            let (data, response) = try await URLSession(configuration: .ephemeral).data(for: req)
            guard let http = response as? HTTPURLResponse else { return "read failed: no reply" }
            guard http.statusCode == 200 else { return "read failed: the server answered \(http.statusCode)" }
            let rows = ABTests.decode(data)
            UserDefaults.standard.set(data, forKey: Self.cacheKey)
            let running = rows.filter(\.isRunning).map { "\($0.key) v\($0.version)" }
            return "\(rows.count) test(s) read, running: \(running.isEmpty ? "none" : running.joined(separator: ", ")); in force from the next launch"
        } catch {
            return "read failed: \(error.localizedDescription)"
        }
    }

    // MARK: Debug builds only

    /// A variant forced on this phone (debug builds only; nil in release).
    func forcedVariant(for key: ABTestKey) -> String? {
        #if DEBUG
        return UserDefaults.standard.string(forKey: Self.forcedPrefix + key.rawValue)
        #else
        return nil
        #endif
    }

    #if DEBUG
    /// The last ab_exposure this phone sent, in words.
    private(set) var debugLastExposure = "none this launch"

    /// Force a variant on this phone (takes effect at once); nil clears it.
    func debugForce(_ variant: String?, for key: ABTestKey) {
        let k = Self.forcedPrefix + key.rawValue
        if let variant { UserDefaults.standard.set(variant, forKey: k) } else { UserDefaults.standard.removeObject(forKey: k) }
    }

    /// Save a sample running test (pit fall: control 0.5 s / slow 1.0 s) as if
    /// it had been read from the table, so the whole path can be checked in
    /// the simulator without touching the database.  In force from the next
    /// launch; the next successful read of the table replaces it.
    func debugSaveSampleTest() {
        let sample = """
        [{"key":"pit_fall_seconds","status":"running","version":1,"min_app_version":"1.1.0",
          "variants":[{"name":"slow","weight":50,"value":1.0},{"name":"control","weight":50,"value":0.5}]}]
        """
        UserDefaults.standard.set(Data(sample.utf8), forKey: Self.cacheKey)
        UserDefaults.standard.set("sample test saved on this phone; in force from the next launch", forKey: Self.lastCheckKey)
    }

    /// One line per known setting, for Settings > Debug.
    var debugSummary: String {
        ABTestKey.allCases.map { key in
            let test = testsThisLaunch.first { $0.key == key.rawValue }
            let a = assignment(for: key)
            let state = test.map { "\($0.status), v\($0.version)" } ?? "no test"
            let mine = a.map { "variant \($0.variant) (value \($0.value), bucket \($0.bucket))" } ?? "normal game"
            let forced = forcedVariant(for: key).map { ", forced: \($0)" } ?? ""
            return "\(key.rawValue): \(state) → \(mine)\(forced)"
        }.joined(separator: "\n")
    }
    #endif
}
