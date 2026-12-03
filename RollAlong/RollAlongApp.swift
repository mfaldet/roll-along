import SwiftUI

@main
struct RollAlongApp: App {
    @StateObject private var gameState = GameState()
    @StateObject private var store     = StoreKitManager.shared
    @StateObject private var ads       = AdManager.shared
    @Environment(\.scenePhase) private var scenePhase

    init() {
        // One audio-session setup for the whole app, before any sound, clip
        // or ad can run: .ambient mixes with other apps' audio and respects
        // the silent switch (see AudioManager).
        AudioManager.shared.configureSessionAtLaunch()
    }

    /// True when launched by the UI test runner with `--skip-onboarding`.
    /// Setting `seenOnboarding = true` in the GameState before the first
    /// frame prevents the onboarding overlay from blocking UI test navigation.
    private var isUITesting: Bool {
        CommandLine.arguments.contains("--skip-onboarding")
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .onAppear {
                    if isUITesting { gameState.seenOnboarding = true }
                    // Cold launch = an app open (Welcome Gift timing).  The
                    // .active phase change below may also fire; a second call
                    // in the same process never double-counts.
                    gameState.registerAppActive()
                }
                .environmentObject(gameState)
                .environmentObject(store)
                .environmentObject(ads)
                .task {
                    // A/B tests: read the ab_tests table and save it for the
                    // next launch.  This launch keeps the tests it started with.
                    if !CommandLine.arguments.contains("--uitesting") {
                        await ABTestStore.shared.refresh()
                    }
                }
                .task {
                    // Look for a newer level pack.  If one is accepted it is
                    // saved and used from the next launch; this launch keeps
                    // the pack it started with.
                    if !CommandLine.arguments.contains("--uitesting") {
                        await LevelPackStore.refresh()
                    }
                }
                .task {
                    // Bootstrap StoreKit — fetch product catalogue from the
                    // App Store and re-check non-consumable entitlements
                    // (the unlimited unlock).
                    await store.bootstrap(with: gameState)
                }
                .task {
                    // Bootstrap Google Mobile Ads — initialises the SDK and
                    // pre-loads the first rewarded ad so the "Watch ad" tap is
                    // instant.  No ATT prompt — ads are always non-personalised.
                    await ads.bootstrap(with: gameState)
                }
                .task {
                    // Restore a persisted Sign in with Apple session (refresh
                    // token in the Keychain) so the player stays signed in
                    // across launches without re-authenticating.
                    // Under the UI-test runner (`--uitesting`) the saved session
                    // is NOT restored, so the tests always start signed out — on
                    // a simulator and on a phone that has signed in before alike.
                    // The saved session is untouched; a normal launch restores it.
                    if !CommandLine.arguments.contains("--uitesting") {
                        await AppleAuthManager.shared.restoreSession()
                    }
                    // A restored session does not go through `onSignedIn`
                    // (installed below), so send the accent color and ball
                    // here too.  A no-op when signed out.
                    gameState.syncMyLook()
                    // From here on, any sign-in — from Settings OR from the
                    // "Sign in to play with friends" prompt — creates/updates
                    // the player's public profile row.  Without this the row
                    // was only created when the sign-in happened on the
                    // Settings screen, and clans/friends failed for a player
                    // who signed in from the prompt.  (Installed AFTER the
                    // silent session restore above, so a restore never
                    // overwrites the server profile with this device's stats.)
                    let state = gameState
                    AppleAuthManager.shared.onSignedIn = { [weak state] in
                        guard let state else { return }
                        let name  = state.playerName.isEmpty ? PresetNames.defaultNickname : state.playerName
                        let level = state.highestUnlocked
                        let stars = state.totalStars
                        let coins = state.totalCoins
                        let lives = state.totalLives
                        Task {
                            // Logged, not silently dropped, if the save fails.
                            do {
                                _ = try await SocialClient.shared.upsertMyProfile(
                                    displayName:     name,
                                    climbLevel:      level,
                                    highestUnlocked: level,
                                    totalStars:      stars,
                                    coinsCollected:  coins,
                                    lives:           lives
                                )
                            } catch {
                                #if DEBUG
                                print("[RollAlong] Profile save after sign-in failed: \(error)")
                                #endif
                            }
                            // After the row exists: accent color and ball.
                            await MainActor.run { state.syncMyLook() }
                        }
                    }
                }
                .task {
                    // Trophy bootstrap, in order, every launch:
                    // 1. First-launch-with-trophies backfill (S0-T4, wired at
                    //    S1-T1): grandfather every trophy the save's existing
                    //    stats already earn, once, BEFORE live play.  Idempotent
                    //    across relaunches (the engine short-circuits after the
                    //    first run).
                    gameState.activateTrophies()
                    // 1b. Once per install: fit the saved game to the level
                    //     pack (a player who was past the last level is placed
                    //     on it).  After the backfill above, so trophies
                    //     already earned from the old levels are kept.
                    gameState.fitProgressToLevelPack()
                    //     Then settle, once, what the player had already
                    //     done before the 1.1 rewards existed: pay the
                    //     full-clear bonus for levels already fully cleared.
                    gameState.settleRewardsFromBefore11()
                    //     Home may now show its one-time moments: the bonus
                    //     message, then any collection pick that is owed.
                    gameState.homeMomentsSignal += 1
                    // 2. Reconcile the iCloud key-value ratchet mirror (S3-T8):
                    //    union-restores unlocks after a delete+reinstall and
                    //    converges multiple devices.  A local-only no-op until
                    //    the iCloud KV entitlement is added (graceful degrade).
                    _ = TrophyCloudMirror.shared.reconcile(engine: gameState.trophyEngine)
                    // 3. Push the unioned unlock set to the backend (S3-T3):
                    //    the anonymous rarity rail (trophy_unlocks) for EVERY
                    //    player — signed-in or not — plus player_trophies when
                    //    signed in.  Anonymous sync is how rarity counts the
                    //    ~100% of players who never sign in.  A no-op when the
                    //    sync-dirty flag is clean.
                    await TrophySyncService.shared.sync(engine: gameState.trophyEngine)
                    // 4. Send any feedback written while offline.
                    await FeedbackOutbox.shared.flush()
                }
                .task {
                    // Cosmetic release dates from the server table (cached;
                    // built-in dates when offline; never in tests).  Its own
                    // task so it doesn't wait behind trophy sync.
                    await CosmeticCalendarStore.shared.refreshIfDue()
                }
                .onAppear {
                    // Cold-start analytics ping.  AnalyticsClient.shared
                    // initialises the persistent user_id + session_id on
                    // first access.
                    AnalyticsClient.shared.track(
                        "app_launch",
                        properties: [
                            "level":           .int(gameState.currentLevel),
                            "lives":           .int(gameState.displayedLives),
                            "coin_balance":    .int(gameState.coinBalance),
                            "total_stars":     .int(gameState.totalStars),
                            "highest_unlocked": .int(gameState.highestUnlocked),
                        ]
                    )
                }
                .onAppear {
                    // Install the foreground-presentation delegate and bring the
                    // lives-restock notification in line with the current state
                    // (it may have fired / become moot while the app was closed).
                    NotificationManager.shared.start()
                    gameState.reconcileLivesNotification()
                }
                .onAppear {
                    // Live cross-device trophy convergence WHILE the app is open
                    // (S3-T8 gap): observe iCloud KV external changes so an unlock
                    // earned on another device reconciles in immediately, not just
                    // at the next launch/foreground pass. On each change we pull
                    // the cloud union in and flush the (now dirty-flagged) ledger
                    // to the Supabase rails — the same reconcile→sync ordering the
                    // launch task uses. A pure no-op when the iCloud KV entitlement
                    // is absent (graceful degrade; no observer registered).
                    TrophyCloudMirror.shared.start(engine: gameState.trophyEngine) {
                        Task {
                            await TrophySyncService.shared.sync(
                                engine: gameState.trophyEngine)
                        }
                    }
                }
        }
        .onChange(of: scenePhase) { _, newPhase in
            switch newPhase {
            case .background, .inactive:
                // Best-effort flush so events don't get lost when the user
                // backgrounds the app.
                AnalyticsClient.shared.flush()
                if newPhase == .background {
                    gameState.registerAppBackgrounded()
                    // No ad loads or retries while in the background.
                    ads.appDidEnterBackground()
                }
            case .active:
                // Mint a new session if we've been idle long enough that
                // the previous one shouldn't count as "the same session".
                // Threshold: 5 minutes.  Implemented inside startNewSession
                // via tracking the last-active timestamp.
                AnalyticsClient.shared.track("app_resume")
                // A return after 30+ minutes away counts as a new app open.
                gameState.registerAppActive()
                // With no rewarded ad ready and none loading, load one now.
                ads.appDidBecomeActive()
                // Re-affirm the lives-restock alert against time elapsed while
                // backgrounded (regen kept accruing; the alert may need to be
                // rescheduled or cleared).
                gameState.reconcileLivesNotification()
                // Trophy catch-up on resume: pull any cross-device iCloud
                // updates (S3-T8) and flush unlocks earned offline to the
                // rarity rail (S3-T3).  Both no-op when nothing changed.
                Task {
                    // Renew the sign-in first (it may have expired while the
                    // app was in the background), so the calls below and every
                    // screen use a fresh token.
                    await AppleAuthManager.shared.renewIfNeeded()
                    _ = TrophyCloudMirror.shared.reconcile(engine: gameState.trophyEngine)
                    await TrophySyncService.shared.sync(engine: gameState.trophyEngine)
                    await FeedbackOutbox.shared.flush()
                    // Cosmetic release dates (at most every 6 h; never in tests).
                    await CosmeticCalendarStore.shared.refreshIfDue()
                }
            @unknown default:
                break
            }
        }
    }
}
