import SwiftUI
import CoreMotion
import UIKit
import AVFoundation

// ---------------------------------------------------------------------------
// BallGameView — tilt-driven marble game.
//
// White = safe platform. Black rectangles = holes. Iridescent circle = goal.
// A coloured border traces the screen edge and reacts to game state:
//   grey  → playing normally
//   red   → ball fell (oops)
//   green → level complete
// ---------------------------------------------------------------------------

// The corner radius the in-game border uses so it follows the screen's curve.
//
// iOS has no public API for the display's corner radius.  This used to read a
// private UIScreen key, which App Review can reject and which gives no
// guarantee on new models.  Instead: a table of the published radii of every
// iPhone iOS 18 supports, keyed by the panel's native pixel height (public
// `nativeBounds`, fixed in portrait).  A model not in the table (a phone newer
// than this build) gets 62, the radius of every current Pro, Pro Max and Air
// panel; a phone with no home indicator (iPhone SE) gets square corners.
// Display Zoom changes the point size, so the radius is scaled by
// scale / nativeScale to keep it on the same physical curve.
private var screenCornerRadius: CGFloat {
    guard let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene }).first else { return 55 }
    let screen = scene.screen
    let base = DisplayCorner.radius(nativeHeight: max(screen.nativeBounds.height,
                                                      screen.nativeBounds.width))
    let zoom = screen.nativeScale > 0 ? screen.scale / screen.nativeScale : 1
    return base * min(max(zoom, 0.8), 1.25)
}

/// Published display corner radii (points) by native panel height (pixels).
enum DisplayCorner {
    static let byNativeHeight: [Int: CGFloat] = [
        1334: 0,       // iPhone SE (2nd, 3rd gen) — square
        1792: 41.5,    // iPhone XR, 11
        2340: 44,      // iPhone 12 mini, 13 mini
        2436: 39,      // iPhone X, XS, 11 Pro
        2532: 47.33,   // iPhone 12, 12 Pro, 13, 13 Pro, 14, 16e
        2556: 55,      // iPhone 14 Pro, 15, 15 Pro, 16
        2622: 62,      // iPhone 16 Pro, 17, 17 Pro
        2688: 39,      // iPhone XS Max, 11 Pro Max
        2736: 62,      // iPhone Air
        2778: 53.33,   // iPhone 12 Pro Max, 13 Pro Max, 14 Plus
        2796: 55,      // iPhone 14 Pro Max, 15 Plus, 15 Pro Max, 16 Plus
        2868: 62,      // iPhone 16 Pro Max, 17 Pro Max
    ]
    /// Radius for a model not in the table (newer than this build).
    static let newModelDefault: CGFloat = 62

    static func radius(nativeHeight: CGFloat) -> CGFloat {
        byNativeHeight[Int(nativeHeight.rounded())] ?? newModelDefault
    }
}

private enum GamePhase: Equatable {
    case playing, fell, levelComplete
}

/// One-of-any cosmetic selection used by the post-tutorial reward
/// modal.  Each case wraps the picked item from its respective
/// category; the modal holds at most one of these at a time, so a
/// pick in any row replaces a pick in any other row.
/// Phases of the first-time Level 1 tutorial.  The level layout is
/// gradually revealed: ball alone → ball + coins → ball + coins + hole.
/// `notTutorial` is used both for L1 replays (after the first clear)
/// and for every other level — the regular spawn-lock / "Tap to
/// start" flow.
///
/// Transitions are linear except for the tutorial-fall escape hatch:
/// if the player falls into the hole during `.playing`, we drop them
/// to `.notTutorial` for the rest of the session so the respawn shows
/// the standard hint rather than restarting the phased tour.
enum TutorialPhase: Equatable {
    case introHint        // "Hold your phone flat. Tap to start the level."
    case freeRoaming      // ball can move, empty map (no coins, no hole)
    case showCoinsHint    // locked, coins visible, "Tilt your phone to roll the ball…"
    case collectingCoins  // ball can move, coins pickable, no hole
    case showHoleHint     // locked, coins banked + hole visible, "Avoid the hole…"
    case playing          // normal play with full layout (still first attempt)
    case notTutorial      // standard level flow — replays, other levels, post-fall
}

private enum BorderPhase: Equatable {
    /// Ball is spawned but the player hasn't started yet — physics is
    /// paused, the border shows a distinct white "armed" colour, and a
    /// "Tap to start" hint sits above the ball.  Either taps the screen
    /// or waits ~1.5s and play begins automatically.
    case arming
    case normal, fell, won
}

struct BallGameView: View {
    @EnvironmentObject var gameState: GameState
    @EnvironmentObject var nav:       Navigator
    @EnvironmentObject var ads:       AdManager
    @Environment(\.dismiss) var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    @StateObject private var motion = BallMotion()
    @StateObject private var clock  = PhysicsClock()

    @State private var ball:               Ball?     = nil
    @State private var phase:              GamePhase = .playing
    @State private var arenaSize:          CGSize    = .zero
    @State private var showWelcomeMoment:  Bool      = false
    @State private var showTutorialReward: Bool      = false

    /// The route the marble takes through an Adventure run, sent with the
    /// run's level_complete or level_fail event.  A class so that adding a
    /// point never redraws the view.
    @State private var routeLog = RouteLog()

    #if DEBUG
    /// Settings > Debug > "Show level test buttons".  Off by default.
    @AppStorage(DebugSwitches.showLevelTestButtonsKey) private var debugShowLevelTestButtons = false
    #endif

    // Tutorial-reward pick.  Player chooses ONE free standard-tier
    // Standard COLLECTION (bundle) — picking a card selects the whole set; the
    // Claim button unlocks as soon as a collection is selected.  Stores the
    // selected bundle's id.
    @State private var tutorialBundlePick: String? = nil
    /// Which free collection pick the picker is showing: nil for the
    /// tutorial reward after level 10, or the milestone (50, 100, 200) of a
    /// later pick.
    @State private var pickMilestone: Int? = nil
    /// Where the starter-set picker is: choosing, confirming, or revealing.
    @State private var tutorialStage: TutorialGiftStage = .choose
    /// When the picker appeared (or the reveal began) — drives the one-time
    /// confetti burst.
    @State private var tutorialConfettiStart: Date? = nil
    /// Bumped on each card tap to drive the small celebratory bounce.
    @State private var tutorialPickPulse: Int = 0
    /// True for a moment after a pick: the selected card's bounce.
    @State private var tutorialBouncing: Bool = false
    /// How many reveal tiles have popped in (staggered on the reveal step).
    @State private var tutorialRevealCount: Int = 0

    enum TutorialGiftStage { case choose, confirm, reveal }

    // Lives system (Sprint 4c)
    @State private var showOutOfLives:                Bool   = false
    /// Challenge-of-the-Day "Better Luck Tomorrow" overlay — shown when the
    /// player exhausts their free attempts on a CotD sub-level.
    @State private var showDailyFailed:               Bool   = false
    /// Confirmation before quitting an in-progress CotD run from the home
    /// button — leaving forfeits the day, so we guard against a stray tap.
    @State private var showDailyQuitConfirm:          Bool   = false

    // StoreKit purchase sheets (Sprint 4h)
    @State private var showBuyLivesSheet:             Bool   = false

    // Ad watch state (Sprint 4i).  Disables the button while an ad is in
    // flight and surfaces a soft retry message if loading hasn't completed.
    @State private var adInFlight:                    Bool   = false
    @State private var showAdNotReadyAlert:           Bool   = false

    // Per-attempt progression state
    @State private var levelStartTime:        Date?    = nil
    @State private var coinsPickedThisAttempt: Set<Int> = []    // coin indices 0…2 picked this attempt

    /// S1-T7 `skill_first_try` run flag: true while the CURRENT run is the
    /// player's very first attempt at an uncleared climb level with no fall
    /// or restart yet.  Armed in `spawnBall` when a fresh, never-cleared climb
    /// level is spawned for the first time; a fall (`fireFell`) or any
    /// re-spawn of the same level (Replay/respawn) clears it.  Read once, at
    /// the clear, and passed into `recordResult` — the trophy DECISION lives in
    /// the GameState funnel, never here.
    @State private var firstAttemptClean: Bool = false
    /// The climb level `firstAttemptClean` is currently armed for — a second
    /// spawn of the SAME level (a re-attempt) must disarm it, so `spawnBall`
    /// only arms when spawning a level it hasn't armed for this session.
    @State private var firstAttemptArmedLevel: Int? = nil

    /// Spawn-lock — when set, physics is paused and the player sees a
    /// "Tap to start" hint over the ball.  Cleared by tap-to-start OR
    /// when the time elapses naturally (whichever happens first).  Set
    /// on every spawn (new level, Replay, Play Now after refill) so the
    /// ball never starts rolling before the player is mentally ready.
    @State private var spawnLockUntil: Date? = nil
    private let spawnLockDuration: TimeInterval = 1.5

    /// L1 first-time-play tutorial phase.  Defaults to `.notTutorial`
    /// for every level except the first attempt of L1, which is
    /// initialised to `.introHint` inside `spawnBall`.
    @State private var tutorialPhase: TutorialPhase = .notTutorial

    /// Tracks coins awarded mid-attempt via the L1 tutorial's
    /// Phase-2→3 bank-and-pay flow.  Added on top of the level-clear
    /// reward when computing `lastClearedCoinReward` so the "Level
    /// Clear" screen reports the full +5 (3 tutorial coins + 2 first
    /// clear bonus) instead of just the +2 first-clear portion.
    /// Reset on every spawn so it never leaks across attempts.
    @State private var tutorialCoinBonus: Int = 0

    // The equipped cosmetic trail: marks laid where the ball has been, each
    // fading on its own clock where it was laid (see `TrailMarks`).  Cleared
    // each spawn.
    @State private var trailMarks = TrailMarks()
    /// Opacity of the Zen sand groove.  The "smooth the sand" (rake) button
    /// fades this to 0, wipes the trail, then restores it to 1 so the next
    /// strokes draw crisp.  Stays 1 in every other mode.
    @State private var sandClearFade:         Double = 1.0

    // ── Zen Garden tools (all Zen-only; see ZenGardenTools.swift) ──────────
    /// The bottom-right tool dropdown is expanded.
    @State private var zenMenuOpen   = false
    /// Which tool sub-panel is showing (pattern options / item options).
    @State private var zenSubmenu:    ZenSubmenu = .none
    /// Active auto-track pattern, or nil for manual touch-roll.
    @State private var zenPattern:    ZenPattern? = nil
    /// Auto-track speed as a 0…1 fraction (set by the ZenSpeedBar), mapped to a
    /// pattern-advance rate in the tick.  Replaces the old discrete ZenSpeed.
    @State private var zenSpeedFraction: Double = 0.3
    /// Progress along the active pattern (full coverages), advanced each tick.
    @State private var zenPatternPhase = 0.0
    /// Currently-selected prop to drop on the next garden tap (nil = none).
    @State private var zenPlacingItem: ZenItem? = nil
    /// Props placed in the garden this session.
    @State private var zenDecorations: [ZenDecoration] = []
    /// True while the player is holding the garden (manual roll + buttons hidden).
    @State private var zenTouching   = false

    // ── Zen sand accumulation ─────────────────────────────────────────────
    // Unlike the cosmetic trail (a fixed-length fading ribbon), the Zen sand
    // groove is baked into a persistent image that grows until "smooth sand"
    // wipes it — so an auto-pattern left running fills the whole garden and the
    // raked lines stay put.  Updated incrementally (one new segment per move),
    // so cost stays O(1) per frame regardless of how full the garden gets.
    @State private var sandAccumImage: UIImage? = nil
    @State private var lastSandPoint:  CGPoint? = nil
    @State private var sandCanvasSize: CGSize = .zero
    private let sandMinStep: CGFloat = 3.0

    /// Extra life a Snake trail mark gets per coin picked up this attempt —
    /// the eat-and-grow mechanic: the snake's body lasts longer behind it.
    private let snakeGrowthPerCoin: Double = 0.5
    /// Longest a grown Snake can get (seconds of body).
    private let snakeMaxLifetime: Double = 6.0

    /// True when the active mode carves a single persistent sand line
    /// (Zen Garden) instead of the standard fading cosmetic trail.
    private var usesSandTrail: Bool { activeMode.leavesPersistentTrail }

    /// How long each trail mark lives.  The shared lifetime for every trail,
    /// except the Snake, whose body lasts `snakeGrowthPerCoin` longer for
    /// each coin picked up this attempt.
    private var trailLifetime: Double {
        if gameState.equippedTrail == .snake {
            return min(snakeMaxLifetime,
                       TrailMarks.lifetime + Double(coinsPickedThisAttempt.count) * snakeGrowthPerCoin)
        }
        return TrailMarks.lifetime
    }

    /// Mark cap for the current lifetime (a grown Snake needs more marks).
    private var trailCap: Int {
        Int((Double(TrailMarks.cap) * trailLifetime / TrailMarks.lifetime).rounded(.up))
    }

    // MARK: - Coin Pit (collect-count reward round) state
    //
    // The Coin Pit is the shared engine in its "reward" costume: a fixed-time
    // round where coins rain down the screen and the player tilt-rolls to catch
    // them.  No holes, no lives, no progression — a pure payout.  This state is
    // dormant in every other mode (gated by `isCoinPit`, derived from the active
    // mode's `.collectCount` goal), so it cannot touch the climb.
    private struct FallingCoin: Identifiable {
        let id = UUID()
        var x:     CGFloat
        var y:     CGFloat
        var vy:    CGFloat   // fall speed, points/sec
        let size:  CGFloat
        let phase: Double    // spin phase so coins don't pulse in unison
    }
    private let coinPitPayoutPerCoin = CoinPayouts.goldRushPerCoin
    @State private var fallingCoins:       [FallingCoin] = []
    @State private var coinPitDeadline:    Date? = nil
    @State private var coinPitLastRelease: Date? = nil
    @State private var coinPitReleased:    Int = 0
    @State private var zenStart:           Date? = nil   // Zen Garden session start (time leaderboard)
    @State private var coinPitScore:       Int = 0
    @State private var coinPitOver:        Bool = false

    // Ticket staking (Gold Rush economy) — the round is bought up front on the
    // stake overlay: every 30-second block costs `CoinPayouts.goldRushTicketCost`
    // (5) tickets (buy as many blocks as you can afford).  Tickets are consumed
    // on Start; quitting early refunds the tickets of every FULL un-played
    // 30 s block.  The optional ×2-coins boost is bought DURING the round for
    // `CoinPayouts.goldRushBoostTicketCost` (10, non-refundable) and doubles
    // the PAYOUT, not the coin count.  Entering with fewer than 5 tickets is
    // blocked on the stake overlay (the Minigames grid grays the tile).
    @State private var coinPitStaked            = false   // round paid & live
    @State private var coinPitStakeTime         = 1       // picker: 30-second blocks (≥1)
    @State private var coinPitTimeTicketsStaked = 0       // BLOCKS bought at Start (clock + refund math)
    @State private var coinPitStakedMultiplier  = 1       // 1, or 2 after the in-round buy

    /// The catch target if the active mode is a collect-count round, else nil.
    private var coinPitTarget: Int? {
        if case let .collectCount(n) = activeMode.goal { return n }
        return nil
    }
    /// True only while presenting a Coin Pit round.
    private var isCoinPit: Bool { coinPitTarget != nil }

    /// True while playing the Challenge of the Day (the one-shot daily gauntlet).
    private var isDaily: Bool {
        if case .oneShot = activeMode.progression { return true }
        return false
    }

    /// Modes the "Tap to Start / Auto Start" setting applies to: Adventure
    /// and Challenge Tracks.  (The Challenge of the Day, `.oneShot`, is held
    /// back from v1.0; add it here if it comes back.)
    private var startSettingApplies: Bool {
        switch activeMode.progression {
        case .mainClimb, .challengeTrack: return activeMode.goal == .reachGoal
        default: return false
        }
    }

    /// True when a freshly loaded level stays paused until the player taps.
    private var waitsForTapToStart: Bool { startSettingApplies && gameState.tapToStart }

    /// The start-of-level lock: open-ended with Tap to Start, otherwise the
    /// short automatic beat.  The level clock starts when the lock releases,
    /// never when the level loads.
    private var newSpawnLock: Date {
        waitsForTapToStart ? .distantFuture : .now.addingTimeInterval(spawnLockDuration)
    }

    /// Round length bought at Start: 30-second blocks bought (5 tickets each) × 30 s.
    private var coinPitStakedDuration: TimeInterval {
        Double(max(1, coinPitTimeTicketsStaked)) * GameState.goldRushSecondsPerTicket
    }
    /// Coins dropped this round: the base per-30 s target × time blocks bought.
    /// The ×2 boost deliberately does NOT scale the coin COUNT — flooding the
    /// field with 4–5× coins tanked the frame rate — it doubles the PAYOUT
    /// instead (see the live credit and the payout overlay).
    private var coinPitEffectiveTarget: Int? {
        coinPitTarget.map { $0 * max(1, coinPitTimeTicketsStaked) }
    }

    // Last-completion results (for the win overlay)
    @State private var lastClearedTime:        TimeInterval = 0
    @State private var lastClearedStars:       Int          = 0
    @State private var lastClearedCoinIndices: Set<Int>     = []
    @State private var lastClearedCoinReward:  Int          = 0
    /// The full-clear bonus inside `lastClearedCoinReward` (0 for none).
    @State private var lastClearedFullClearBonus: Int       = 0
    @State private var lastClearedIsNewBestStars: Bool      = false

    // Animation-polish triggers (keyframe animators key off these)
    @State private var squashTrigger:      Int       = 0   // on wall bounce
    @State private var shakeTrigger:       Int       = 0   // on .fell
    @State private var goalBurst:          GoalBurstEvent? = nil

    // MARK: - Pit-fall animation
    //
    // When the ball enters a pit we don't snap straight to the end screen.
    // Instead we freeze physics, fire the loss feedback once, and play a
    // short "the ball sinks into the depth" animation — the ball drops,
    // shrinks, and fades out as if it fell down a deep hole.  Only once it
    // has vanished do we surface Oops / Out-of-Lives.  This both reads far
    // better than a ball snapping out of existence AND fixes the old bug
    // where an out-of-lives fall left `phase == .playing`, so `tick` kept
    // running and re-fired the fall feedback every frame (constant buzz +
    // the screen jerking left while the ball jittered in the pit).
    //
    // `isSinkingIntoPit` freezes the physics tick; `pitSunk` is the
    // animation driver (false = at the rim, true = fallen away).  A
    // one-shot landing reaction (splash / ember burst / smoke poof, keyed
    // to the equipped Pit) is triggered via `pitLandingEvent`.
    @State private var isSinkingIntoPit:   Bool      = false
    @State private var pitSunk:            Bool      = false
    @State private var pitLandingEvent:    PitLandingEvent? = nil

    /// How long the ball takes to fall out of view into the pit.
    private let pitFallDuration: TimeInterval = 0.5
    /// How far (in points) the ball drifts downward as it sinks — well past
    /// the hole rim so it clearly disappears into depth.
    private var pitFallDepth: CGFloat { effectiveBallRadius * 7 }

    private let ballRadius:  CGFloat = 18
    private let coinRadius:  CGFloat = 9
    private let tickRate              = 1.0 / 60.0

    /// The game mode this screen is presenting.  Every Roll Along experience
    /// runs the same tilt-physics engine wearing a different costume; the mode
    /// supplies the rules that differ (HUD flags, control scheme, fail/win
    /// behaviour, progression).  Injected at construction and defaulting to the
    /// endless climb, so every existing `BallGameView()` call site is unchanged
    /// — only an explicit `BallGameView(activeMode:)` (e.g. from a mode picker)
    /// selects something else.
    let activeMode: GameMode

    /// Only `activeMode` is injected; every `@State` / `@StateObject` keeps its
    /// declared default, so this single-parameter init is all SwiftUI needs.
    init(activeMode: GameMode = GameModeCatalogue.climb) {
        self.activeMode = activeMode
    }

    /// The ball's actual radius after the equipped skin's size modifier
    /// is applied.  Every skin is full-size except Pluto (0.5×), the
    /// dwarf planet from the Planets bundle.  Used for BOTH rendering
    /// (frame sizing) and physics (wall bounce, coin pickup, goal /
    /// hole collision) so the small marble behaves consistently.
    private var effectiveBallRadius: CGFloat {
        ballRadius * gameState.activeSkin.radiusScale
    }

    private var layout: LevelLayout {
        // Hole-free modes (Zen Garden, Coin Pit) roll in an open, hazard-free
        // arena rather than the player's current climb level.  ClimbMode and
        // any holed mode still resolve to the real level layout.
        if !activeMode.hasHoles {
            return LevelLayout.openArena
        }
        let base: LevelLayout
        if case .oneShot = activeMode.progression {
            // Challenge of the Day — a date-seeded BRUTAL gauntlet, far harder
            // than any climb level (and not a climb level number).
            base = LevelLayout.dailyChallenge(seed: gameState.dailyChallengeLayoutSeed)
        } else if case .challengeTrack(let id) = activeMode.progression {
            base = LevelLayout.trackLayout(trackID: id, level: gameState.activeTrackLevel)
        } else {
            base = LevelLayout.layout(for: gameState.currentLevel)
        }
        return gameState.ballStartsAtTop ? base.flipped() : base
    }

    /// Layout actually used for rendering + collision detection on the
    /// current tick.  Identical to `layout` for every level except L1
    /// in the first-time tutorial phases, where holes and/or coins
    /// are progressively revealed:
    ///
    ///   • `.introHint`, `.freeRoaming`         → no coins, no hole
    ///   • `.showCoinsHint`, `.collectingCoins` → coins, no hole
    ///   • `.showHoleHint`, `.playing`,
    ///     `.notTutorial`                       → full layout
    private var effectiveLayout: LevelLayout {
        let base = layout
        switch tutorialPhase {
        case .introHint, .freeRoaming:
            return LevelLayout(
                holeRects:  [],
                start:      base.start,
                goal:       base.goal,
                coins:      [],
                targetTime: base.targetTime,
                goldTime:   base.goldTime,
                tier:       base.tier,
                verified:   base.verified
            )
        case .showCoinsHint, .collectingCoins:
            return LevelLayout(
                holeRects:  [],
                start:      base.start,
                goal:       base.goal,
                coins:      base.coins,
                targetTime: base.targetTime,
                goldTime:   base.goldTime,
                tier:       base.tier,
                verified:   base.verified
            )
        case .showHoleHint, .playing, .notTutorial:
            return base
        }
    }

    /// Coin indices already banked for the level being played — CLIMB ONLY.
    /// Challenge Tracks and the Daily Challenge bank nothing, and in those
    /// modes `gameState.currentLevel` still points at the player's parked
    /// climb level — reading it there would mask coins on a completely
    /// different map (dimmed + uncollectible wherever the climb level's
    /// banked indices happen to land).  Non-climb modes therefore always
    /// present their full coin set.
    private var bankedCoinIndices: Set<Int> {
        guard activeMode.progression.banksPickupCoins else { return [] }
        return gameState.coinsCollected(for: gameState.currentLevel)
    }

    /// Equipped Floor and Pit — read from GameState so the view
    /// re-renders when either is swapped.  Replaces the old `theme`
    /// abstraction since Floor and Pit are now independent picks.
    /// The floor cosmetic in play.  Zen Garden ignores whatever the player
    /// has equipped and lays down the warm `.desert` sand bed, so the raked
    /// groove always reads on sand.  As a side effect every cosmetic floor
    /// overlay (aurora/disco/grass/moon/paper) is skipped, since none of the
    /// `floor == .x` checks match `.desert`.  This is render-only — it never
    /// touches `gameState.equippedFloor`, so the player's real floor returns
    /// the moment they leave Zen.
    private var floor: Floor { usesSandTrail ? .desert : gameState.equippedFloor }
    private var pit:   Pit   { gameState.equippedPit }

    // MARK: - Border state

    /// Whether the spawn-lock is currently engaged (ball frozen at start
    /// with the "Tap to start" hint visible).
    private var isArming: Bool {
        guard let until = spawnLockUntil else { return false }
        return Date.now < until
    }

    /// True when the goal/portal should be rendered.  Hidden during the
    /// early L1 tutorial phases — it appears alongside the hole when
    /// the player has collected the third coin, which is the moment
    /// they need to know there's a target to reach.
    private var showGoalForCurrentPhase: Bool {
        switch tutorialPhase {
        case .introHint, .freeRoaming, .showCoinsHint, .collectingCoins:
            return false
        case .showHoleHint, .playing, .notTutorial:
            return true
        }
    }

    private var borderPhase: BorderPhase {
        if isArming { return .arming }
        switch phase {
        case .playing:       return .normal
        case .fell:          return .fell
        case .levelComplete: return .won
        }
    }

    private var borderColor: Color {
        switch borderPhase {
        // Neutral + armed states wear the equipped Boundary cosmetic; fell (red)
        // and won (green) stay semantic so game-state feedback always reads.
        // "Classic" preserves the climb's original border greys exactly.
        case .arming: return gameState.equippedBoundary == .classic
            ? Color(white: 0.95) : gameState.equippedBoundary.edgeColor   // brightened = "ready"
        case .normal: return gameState.equippedBoundary == .classic
            ? Color(white: 0.68) : gameState.equippedBoundary.color
        case .fell:   return Color(red: 0.95, green: 0.15, blue: 0.15)
        case .won:    return Color(red: 0.25, green: 0.90, blue: 0.45)
        }
    }

    // MARK: - Body

    var body: some View {
        GeometryReader { geo in
            ZStack {
                // Themed floor
                floor.color.ignoresSafeArea()

                // Aurora theme: a few faint ribbons of light over the dark base.
                // Renders under Reduce Motion too (the ribbons hold still).
                if floor == .aurora {
                    auroraShimmerOverlay
                        .ignoresSafeArea()
                        .allowsHitTesting(false)
                }

                // Quality round (Haunted / Cosmos / Lava Flow): Fog, Midnight
                // and Ember floors draw a slow overlay of their own; each
                // freezes its clock under Reduce Motion.
                if floor == .fog || floor == .midnight || floor == .ember {
                    FloorOverlayView(floor: floor)
                        .ignoresSafeArea()
                        .allowsHitTesting(false)
                }

                // Disco floor — dark glass dance-floor panels, a few of them
                // glowing softly in turn.  Renders under Reduce Motion too:
                // its clock stops and the lit panels hold still.
                if floor == .disco {
                    discoFloorOverlay
                        .ignoresSafeArea()
                        .allowsHitTesting(false)
                }

                // Open Sea floor (Ocean) — slow swell lines and drifting foam
                // over deep water.  Its clock freezes under Reduce Motion.
                if floor == .openSea {
                    FloorOverlayView(floor: .openSea)
                        .ignoresSafeArea()
                        .allowsHitTesting(false)
                }

                // Shallows floor (Water set) — slow sunlight on shallow water.
                // Renders under Reduce Motion too: its clock stops and the
                // light lies still.
                if floor == .shallows {
                    FloorOverlayView(floor: .shallows)
                        .ignoresSafeArea()
                        .allowsHitTesting(false)
                }

                // Grass floor (Golf bundle) — fairway turf with
                // randomly-distributed grass tufts that sway in the
                // breeze plus drifting seed/firefly motes.  Renders
                // under Reduce Motion too: the clock freezes so the
                // tufts hold still and the motes are skipped.
                if floor == .grass {
                    grassFloorOverlay
                        .ignoresSafeArea()
                        .allowsHitTesting(false)
                }

                // Moon floor (Space Travel bundle) — lunar regolith with
                // scattered craters whose rim light slowly drifts, plus
                // twinkling star-glint dust.  Renders under Reduce Motion
                // too: the clock freezes to the classic static craters
                // and the dust is skipped.
                if floor == .moon {
                    moonFloorOverlay
                        .ignoresSafeArea()
                        .allowsHitTesting(false)
                }

                // Eclipse floor (Eclipse bundle) — a dark starlit sky with a
                // glowing golden corona ring that slowly pulses.  Skipped under
                // Reduce Motion (the static dark base remains).
                if floor == .eclipse && !reduceMotion {
                    eclipseFloorOverlay
                        .ignoresSafeArea()
                        .allowsHitTesting(false)
                }

                // Grid City floor (Neon City bundle) — synthwave neon
                // perspective grid receding to a horizon.  The scroll is
                // frozen internally under Reduce Motion, so it renders in
                // both cases and still shows the grid texture.
                if floor == .gridCity {
                    gridCityFloorOverlay
                        .ignoresSafeArea()
                        .allowsHitTesting(false)
                }

                // Overcast floor (Storm set) — slowly rolling dark cloud,
                // faint driving rain and rare forked lightning.  Its clock
                // freezes under Reduce Motion (still cloud and rain, no flash).
                if floor == .overcast {
                    FloorOverlayView(floor: .overcast)
                        .ignoresSafeArea()
                        .allowsHitTesting(false)
                }

                // Brass Works floor (Clockwork bundle) — riveted brass/
                // bronze plating whose engraved cogs slowly turn beneath
                // a traveling sheen.  Renders under Reduce Motion too:
                // the clock freezes (cogs at their original angle) and
                // the sheen is skipped.
                if floor == .brass {
                    brassFloorOverlay
                        .ignoresSafeArea()
                        .allowsHitTesting(false)
                }

                // Waiting Room floor (end room gift, 1.1) — white with a faint,
                // slow color-shifting glow.  Its clock freezes under Reduce
                // Motion, so it renders in both cases.
                if floor == .waitingRoom {
                    FloorOverlayView(floor: .waitingRoom)
                        .ignoresSafeArea()
                        .allowsHitTesting(false)
                }

                // Money Full floor (top-coin-pack ($49.99) IAP secret) — an overlapping
                // tiled stack of $100 bills.  Static, so it renders under Reduce
                // Motion too.
                if floor == .moneyFull {
                    moneyFloorOverlay
                        .ignoresSafeArea()
                        .allowsHitTesting(false)
                }

                // Paper-world floor overlays (ruled lines, grids, fold shadows…).
                // Zen Garden borrows the Desert floor's sand COLOR only: its
                // raked bed stays plain sand, without the Desert floor's
                // cracked earth and flagstones.
                if !usesSandTrail {
                    paperFloorOverlay(geo: geo)
                        .ignoresSafeArea()
                        .allowsHitTesting(false)
                }

                // Graphite trail (Paper world): drawn over the floor, UNDER the
                // holes — the streak should appear cut by the page tear.
                if usesSandTrail {
                    if sandAccumImage != nil {
                        trailOverlay(geo: geo)
                            .opacity(sandClearFade)
                            .allowsHitTesting(false)
                    }
                } else if gameState.equippedTrail != .none && trailMarks.count >= 2 {
                    trailOverlay(geo: geo)
                        .allowsHitTesting(false)
                }

                // Zen Garden — a permanent raked border framing the sand, filling
                // the outer margin the rake pattern doesn't reach.
                if usesSandTrail {
                    zenBorderOverlay(size: geo.size)
                        .allowsHitTesting(false)
                }

                // Zen Garden props (stones, bonsai…) — under the ball so the
                // marble rolls over them.
                if usesSandTrail {
                    ZenDecorationLayer(decorations: zenDecorations, size: geo.size)
                }

                // Hole zones (themed) — only modes that use holes draw them.
                // ClimbMode has holes, so this is unchanged today; hole-free
                // modes (Zen Garden, Coin Pit) render no pits.
                if activeMode.hasHoles {
                    holeLayer(geo: geo)
                }

                // Coins (not-yet-collected this attempt, not-yet-banked overall)
                coinLayer(geo: geo)

                // Coin Pit: the raining coins for the reward round (catch is
                // resolved in the tick; this layer is purely cosmetic).
                if isCoinPit {
                    fallingCoinLayer(geo: geo).allowsHitTesting(false)
                }

                // Goal — three renderer paths:
                //
                //   • `.target`  → simpleBullseyeTarget (3-ring default)
                //   • `.archery` → archeryTargetGoal    (FITA 5-band)
                //   • everything else (incl. .rainbow) → rainbowHole
                //                  (particle Canvas; .rainbow gets the
                //                   restored full-spectrum sparkly portal)
                //
                // Hidden during the early L1 tutorial phases — the
                // portal "spawns" alongside the hole when the player
                // collects their third coin (showHoleHint onward).
                if activeMode.goal == .reachGoal, showGoalForCurrentPhase {
                    Group {
                        GoalSkinView(goal: gameState.equippedGoal)
                    }
                    .frame(width: ballRadius * 2.8, height: ballRadius * 2.8)
                    .position(goalPoint(in: geo.size))
                    .transition(.opacity)
                }

                // Ball
                if let ball {
                    marbleView
                        .frame(width: effectiveBallRadius * 2, height: effectiveBallRadius * 2)
                        .keyframeAnimator(
                            initialValue: BallSquash.identity,
                            trigger: squashTrigger
                        ) { content, value in
                            content.scaleEffect(x: value.scaleX, y: value.scaleY)
                        } keyframes: { _ in
                            // Pinch on impact, spring back with a tiny overshoot.
                            KeyframeTrack(\.scaleX) {
                                LinearKeyframe(1.18, duration: 0.06)
                                SpringKeyframe(1.0,  duration: 0.32, spring: .bouncy)
                            }
                            KeyframeTrack(\.scaleY) {
                                LinearKeyframe(0.78, duration: 0.06)
                                SpringKeyframe(1.0,  duration: 0.32, spring: .bouncy)
                            }
                        }
                        // Pit-fall sink — driven by the explicit
                        // withAnimation in `beginPitFall`.  The ball
                        // shrinks (receding into depth), drops below the
                        // rim, and fades out, so by the time the end card
                        // appears it has fully disappeared into the pit.
                        .scaleEffect(pitSunk ? 0.12 : 1.0)
                        .position(ball.position)
                        .offset(y: pitSunk ? pitFallDepth : 0)
                        .opacity(pitSunk ? 0.0 : 1.0)
                        .scaleEffect(phase == .playing ? 1.0 : 0.05)
                        .opacity(phase == .playing ? 1.0 : 0.0)
                        .animation(.easeIn(duration: 0.28), value: phase)
                }

                // Pit landing reaction — splash / embers / smoke that
                // erupts the instant the ball drops into the pit.  Keyed to
                // the equipped Pit so each cosmetic feels distinct.
                if let landing = pitLandingEvent {
                    // No .ignoresSafeArea() — the Canvas shares the ball's
                    // coordinate space so the splash lands exactly where the
                    // ball dropped (event.center == the fall position).
                    PitLandingView(event: landing)
                        .allowsHitTesting(false)
                }

                // Goal burst — one-shot particle blast on goal reach
                if let burst = goalBurst {
                    GoalBurstView(event: burst, accent: gameState.equippedGoal.accentColor)
                        .ignoresSafeArea()
                        .allowsHitTesting(false)
                }

                // Zen Garden input — a transparent layer over the garden that
                // turns finger-holds into a free roll (and taps into prop
                // placement).  Sits above the ball so the whole garden reacts
                // uniformly; the HUD + tool buttons render after it, so they
                // capture their own taps first.  Auto-pattern disables it (the
                // ball drives itself).
                if usesSandTrail && (zenPattern == nil || zenPlacingItem != nil) {
                    zenInputLayer(size: geo.size)
                }

                // HUD — just the level label
                hud(safeBottom: geo.safeAreaInsets.bottom)

                // Lives HUD — top-left.  Always visible (including tutorial
                // levels) so the player has a consistent place to check on
                // their lives.  Failure on tutorial levels still
                // doesn't cost a life — that's handled in handleFell —
                // but the HUD itself is permanent UI furniture.
                // Only consume-lives modes show the lives HUD;
                // unlimited modes (Zen, Coin Pit) have no lives to display.
                // ClimbMode consumes, so this stays visible today.
                if activeMode.lives == .consume {
                    livesHUDOverlay(safeTop: geo.safeAreaInsets.top)
                }

                // Challenge of the Day attempts HUD — no real lives here, just
                // the per-sub-level free attempts remaining.
                if isDaily {
                    dailyAttemptsHUDOverlay(safeTop: geo.safeAreaInsets.top)
                }

                // Coin Pit: live round HUD — seconds remaining + coins caught.
                // Gated to the reward round, and only once the round has been
                // bought (the stake overlay owns the screen before that).
                if isCoinPit && coinPitStaked {
                    coinPitHUDOverlay(safeTop: geo.safeAreaInsets.top)
                }

                // Coin Pit: optional in-round ×2-coins boost (10 tickets, `CoinPayouts.goldRushBoostTicketCost`).
                if isCoinPit && coinPitStaked && !coinPitOver {
                    coinPitDoubleButton
                }

                // Spawn-lock "Tap to start" hint — only shown while the
                // lock is engaged.  Sits below the lives HUD, above the
                // home button.  Tap anywhere to release the lock.
                if isArming { tapToStartOverlay }

                // Overlays
                // Oops is suppressed when the player has just used their
                // last life — `showOutOfLives` takes over and surfaces
                // the buy / watch-ad / quit choices instead.  Without
                // this guard, both overlays render in the same frame and
                // the "Oops!" text bleeds through behind Out of Lives.
                if phase == .fell && !showOutOfLives && !showDailyFailed { oopsOverlay }
                if phase == .levelComplete { winOverlay }

                // Coin Pit: round-over payout — the haul, Play Again, Home.
                // Coin Pit never uses .fell/.levelComplete, so this is its
                // only end screen.  Gated so no other mode can surface it.
                if isCoinPit && coinPitOver { coinPitPayoutOverlay }

                // Gold Rush stake screen — buy the round with tickets before
                // the clock starts.  The home button (below) stays on top so
                // the player can back out without spending anything.
                if isCoinPit && !coinPitStaked && !coinPitOver { coinPitStakeOverlay }

                // Out-of-lives overlay — shown when the player tries to play
                // with zero lives.  Sits above the Oops/Win overlays.
                if showOutOfLives { outOfLivesOverlay }

                // Challenge-of-the-Day failure — out of attempts for the day.
                if showDailyFailed { dailyFailedOverlay }

                // Home button — rendered AFTER oops/win overlays so it stays
                // tappable while they're showing.  Hidden during the one-time
                // welcome moment and tutorial reward modal so it doesn't
                // compete for attention with those flows.
                // Home button — also hidden while the player is holding the Zen
                // garden (everything clears so they just roll).
                if !showWelcomeMoment && !showTutorialReward
                    && !(isCoinPit && coinPitOver)
                    && !(usesSandTrail && zenTouching) {
                    homeButtonOverlay(safeBottom: geo.safeAreaInsets.bottom)
                }

                #if DEBUG
                // Debug builds only: stand-ins for tilt, so a level can be
                // failed or finished where the device cannot be tilted.
                if debugShowLevelTestButtons
                    && phase == .playing && activeMode.goal == .reachGoal
                    && !showOutOfLives && !showWelcomeMoment && !showTutorialReward {
                    debugTiltStandIns(size: geo.size, safeTop: geo.safeAreaInsets.top)
                }
                #endif

                // Zen Garden tools — bottom-right dropdown (wind ▸ pattern ▸
                // tree).  Replaces the old standalone rake button.  Hidden while
                // the player is holding the garden to roll.
                if usesSandTrail && !zenTouching {
                    ZenToolsOverlay(
                        menuOpen:    $zenMenuOpen,
                        submenu:     $zenSubmenu,
                        pattern:     $zenPattern,
                        placingItem: $zenPlacingItem,
                        haptics:     gameState.hapticsEnabled,
                        onSmoothSand: { smoothSand() },
                        onClearItems: { zenDecorations.removeAll() }
                    )
                    .padding(.bottom, geo.safeAreaInsets.bottom)
                }

                // Continuous auto-track speed — a vertical drag bar on the upper
                // half of the right edge, shown only while a pattern is running.
                if usesSandTrail && zenPattern != nil && !zenTouching {
                    HStack {
                        Spacer()
                        ZenSpeedBar(fraction: $zenSpeedFraction, haptics: gameState.hapticsEnabled)
                    }
                    .frame(maxHeight: .infinity, alignment: .top)
                    .padding(.top, geo.safeAreaInsets.top + 54)
                    .padding(.trailing, 18)
                }

                if showWelcomeMoment       { welcomeMomentOverlay }
                if showTutorialReward      { tutorialRewardOverlay }

                // Trophy moment host.  Renders NOTHING until a result overlay
                // drains the queue (never during play — the queue's own gating
                // enforces that).  The moment is a centered card over a scrim
                // that takes every touch, so the next level cannot start until
                // it is dismissed (tap, or about 3 seconds).
                TrophyToastHost(queue: gameState.trophyToasts,
                                hapticsEnabled: gameState.hapticsEnabled,
                                soundEnabled: gameState.soundEnabled)

                // S2-T5: the Platinum-capstone full-screen blowout.  Rendered
                // ONLY on a result surface (`phase != .playing`) so the
                // once-ever moment never lands over a live tilt run — the
                // capstone can only latch during play, but the moment waits for
                // the run to end, exactly like the coalesced banner.  The model
                // gates it to fire exactly once ever.
                if phase != .playing {
                    CapstoneCelebrationHost(
                        model: gameState.capstoneCelebration,
                        skin: gameState.activeSkin,
                        trail: gameState.equippedTrail,
                        hapticsEnabled: gameState.hapticsEnabled,
                        soundEnabled: gameState.soundEnabled)
                }

                // Screen border — always on top, colour reacts to game state
                screenBorder
            }
            // Quick screen-shake when the ball falls.
            .keyframeAnimator(
                initialValue: CGFloat(0),
                trigger: shakeTrigger
            ) { content, value in
                content.offset(x: value)
            } keyframes: { _ in
                LinearKeyframe(-5, duration: 0.04)
                LinearKeyframe( 5, duration: 0.05)
                LinearKeyframe(-4, duration: 0.05)
                LinearKeyframe( 4, duration: 0.05)
                LinearKeyframe(-2, duration: 0.05)
                LinearKeyframe( 0, duration: 0.04)
            }
            .onAppear {
                arenaSize = geo.size
                // Snapshot any accumulated regen ticks into stored `lives`
                // before we read totalLives in spawnBall.
                gameState.commitRegen()
                spawnBall(in: geo.size)
            }
            .onReceive(clock.$tickCount) { _ in
                tick(geoSize: geo.size)
            }
        }
        .ignoresSafeArea()
        .navigationBarBackButtonHidden(true)
        .toolbar(.hidden, for: .navigationBar)
        .onAppear  {
            motion.start(); clock.start(); AudioManager.shared.prepareIfNeeded()
            if activeMode.id == "zen" { zenStart = Date() }
        }
        .onDisappear {
            motion.stop()
            clock.stop()
            refundUnplayedCoinPitBlocks()   // Gold Rush early-exit refund
            if activeMode.id == "zen", let z = zenStart {
                gameState.addZenSeconds(Int(Date().timeIntervalSince(z)))   // Zen time leaderboard + reward
                zenStart = nil
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { clock.stop(); motion.stop() }
            else if phase == .active && self.phase == .playing { clock.start(); motion.start() }
        }
        // Start each newly-selected auto-track from its origin (top-left / outer
        // corner) so the pattern lays down cleanly rather than mid-sweep.
        .onChange(of: zenPattern) { _, _ in zenPatternPhase = 0 }
    }

    // MARK: - Border

    private var screenBorder: some View {
        // RoundedRectangle with the display's corner radius (public table,
        // see `screenCornerRadius`), so the stroke follows the screen curve.
        ZStack {
            RoundedRectangle(cornerRadius: screenCornerRadius, style: .continuous)
                .strokeBorder(borderColor, lineWidth: borderPhase == .normal ? 4 : 5)
                .animation(.easeInOut(duration: 0.35), value: borderPhase)

            // Legendary boundaries wear a bespoke animated texture on top of
            // the base stroke.  It fades out whenever the border leaves the
            // .normal phase so the semantic state colours (arming-bright,
            // fell-red, won-green) always read unobstructed, then fades back
            // in.  Reduce Motion keeps the plain static stroke above.
            if !reduceMotion || gameState.equippedBoundary.textureShowsUnderReduceMotion {
                legendaryBorderOverlay
                    .opacity(borderPhase == .normal ? 1.0 : 0.0)
                    .animation(.easeInOut(duration: 0.35), value: borderPhase)
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }

    // MARK: - Legendary boundary textures
    //
    // Bespoke animated strokes for the Legendary boundaries (see
    // `BoundaryOverlayView`).  Each layers TimelineView-driven motion
    // onto the same screen-tracing RoundedRectangle geometry as the base
    // stroke; Standard/Rare boundaries and Classic stay plain flat strokes.

    private var legendaryBorderOverlay: some View {
        BoundaryOverlayView(boundary: gameState.equippedBoundary,
                            cornerRadius: screenCornerRadius)
    }


    // MARK: - Layout helpers

    private func goalPoint(in size: CGSize) -> CGPoint {
        CGPoint(x: layout.goal.x * size.width, y: layout.goal.y * size.height)
    }

    private func startPoint(in size: CGSize) -> CGPoint {
        CGPoint(x: layout.start.x * size.width, y: layout.start.y * size.height)
    }

    // MARK: - Sub-views

    private func holeLayer(geo: GeometryProxy) -> some View {
        ForEach(Array(effectiveLayout.holeRects.enumerated()), id: \.offset) { _, norm in
            let w = norm.width  * geo.size.width
            let h = norm.height * geo.size.height
            let x = (norm.origin.x + norm.width  / 2) * geo.size.width
            let y = (norm.origin.y + norm.height / 2) * geo.size.height
            ZStack {
                Rectangle().fill(pit.color)
                // Animated pit overlays — Evil flames, Sky clouds, Pond
                // ripples — paint over the base colour.  Reduce Motion
                // suppresses the animation; the static base remains.
                if !reduceMotion {
                    switch pit {
                    // (.evil is drawn art now — see `hasDrawnArt` below.)
                    // (.pond and .nightclub became drawn art in the standard
                    // audit — they draw through `hasDrawnArt` below.)
                    case .sky:       skyPitOverlay
                    case .space:     spacePitOverlay
                    case .eclipse:   eclipsePitOverlay
                    default:         EmptyView()
                    }
                }
                // Drawn pit art (grass, gravestones, strata …) is part of the
                // pit's look, so it shows with Reduce Motion on too; the two
                // Rare pits that move hold still then.
                if pit.hasDrawnArt { PitOverlayView(pit: pit) }

                // Depth shade — a soft inset shadow around the rim plus a
                // darker pooling toward the centre, so EVERY pit (even the
                // flat-colour Standard ones) reads as a recess the ball
                // falls into rather than a painted-on patch.  Drawn last so
                // it deepens the animated overlays too.
                pitDepthShade(width: w, height: h)
            }
            .frame(width: w, height: h)
            .clipped()   // keep the inset-shadow blur inside the hole
            .position(x: x, y: y)
        }
    }


    /// Renders coins for this level.  Coins picked up THIS attempt disappear
    /// instantly so the player gets immediate feedback.  Coins already banked
    /// across past attempts render dimmed but visible (signal that this slot
    /// has already been collected).
    private func coinLayer(geo: GeometryProxy) -> some View {
        let banked = bankedCoinIndices
        return ForEach(Array(effectiveLayout.coins.enumerated()), id: \.offset) { idx, norm in
            if !coinsPickedThisAttempt.contains(idx) {
                coinView(banked: banked.contains(idx), index: idx)
                    .position(
                        x: norm.x * geo.size.width,
                        y: norm.y * geo.size.height
                    )
            }
        }
    }

    /// Animated spinning coin.  The 2D illusion of a 3D spin is achieved by
    /// oscillating scale-X between 0.18 (edge-on, looks like a thin line)
    /// and 1.0 (full face).  A small vertical bob keeps it feeling alive.
    /// Each coin is phased differently so they don't spin in unison.
    ///
    /// Already-banked coins render dimmed and static so the player can see
    /// where the previous coin was without it being grabby.
    @ViewBuilder
    private func coinView(banked: Bool, index: Int) -> some View {
        if banked {
            BankedCoinView(size: coinRadius * 2)
        } else {
            SpinningCoinView(
                size: coinRadius * 2,
                phase: Double(index) * 1.7
            )
        }
    }


    // Floor / pit overlays and the paper-floor textures live in shared
    // views (FloorOverlayView, PitOverlayView, PaperFloorOverlayView,
    // PitDepthShade — end of this file) so the loadout replay previews draw
    // exactly what the game draws.  These forwarders keep the body unchanged.
    private var grassFloorOverlay:    some View { FloorOverlayView(floor: .grass) }
    private var moonFloorOverlay:     some View { FloorOverlayView(floor: .moon) }
    private var discoFloorOverlay:    some View { FloorOverlayView(floor: .disco) }
    private var gridCityFloorOverlay: some View { FloorOverlayView(floor: .gridCity) }
    private var moneyFloorOverlay:    some View { FloorOverlayView(floor: .moneyFull) }
    private var brassFloorOverlay:    some View { FloorOverlayView(floor: .brass) }
    private var eclipseFloorOverlay:  some View { FloorOverlayView(floor: .eclipse) }
    private var auroraShimmerOverlay: some View { FloorOverlayView(floor: .aurora) }
    private var evilPitOverlay:       some View { PitOverlayView(pit: .evil) }
    private var skyPitOverlay:        some View { PitOverlayView(pit: .sky) }
    private var pondPitOverlay:       some View { PitOverlayView(pit: .pond) }
    private var spacePitOverlay:      some View { PitOverlayView(pit: .space) }
    private var eclipsePitOverlay:    some View { PitOverlayView(pit: .eclipse) }
    private var nightclubPitOverlay:  some View { PitOverlayView(pit: .nightclub) }
    private func pitDepthShade(width w: CGFloat, height h: CGFloat) -> some View {
        PitDepthShade(width: w, height: h)
    }
    private func paperFloorOverlay(geo: GeometryProxy) -> some View {
        // Equatable: the static floor textures are drawn once per layout,
        // not on every frame of play.
        PaperFloorOverlayView(floor: floor).equatable()
    }


    /// Trail — the equipped trail's marks, each laid where the ball was and
    /// fading on its own clock where it was laid (`TrailMarks`,
    /// `drawRichTrail`).  Zen Garden draws its persistent sand groove instead.
    private func trailOverlay(geo: GeometryProxy) -> some View {
        Canvas { ctx, size in
            // Zen Garden — the raked-sand groove is a PERSISTENT furrow baked
            // into an image (see addSandPoint), so a running auto-pattern fills
            // the whole garden and hand-raked lines stay until "smooth sand".
            if usesSandTrail {
                if let img = sandAccumImage {
                    ctx.draw(Image(uiImage: img), in: CGRect(origin: .zero, size: size))
                }
                return
            }
            // Bespoke, animated per-trail rendering (scales, fire→smoke, snow
            // trench, jet-stream, …) — the same renderer the home trail uses,
            // so a trail looks identical everywhere.
            guard trailMarks.count >= 2 else { return }
            drawRichTrail(ctx, points: trailMarks.points,
                          trail: gameState.equippedTrail,
                          t: Date().timeIntervalSinceReferenceDate,
                          times: trailMarks.times,
                          lifetime: trailLifetime,
                          reduceMotion: reduceMotion)
        }
    }

    /// A permanent raked border framing the Zen sand — fills the outer margin
    /// the rake pattern leaves.  Same carved look as the trail (soft depression
    /// + pale carved centre); unaffected by "smooth sand".
    private func zenBorderOverlay(size: CGSize) -> some View {
        Canvas { ctx, _ in
            let inset: CGFloat = 15
            let rect = CGRect(x: inset, y: inset,
                              width: size.width - 2 * inset, height: size.height - 2 * inset)
            let frame = Path(roundedRect: rect, cornerRadius: 30)
            ctx.stroke(frame, with: .color(Color(red: 0.69, green: 0.55, blue: 0.29)), lineWidth: 26)
            ctx.stroke(frame, with: .color(Color(red: 0.98, green: 0.93, blue: 0.79)), lineWidth: 6)
        }
    }



    /// In-game marble.  All rendering is delegated to BallSkinView, which
    /// dispatches to the appropriate Canvas renderer or gradient based on the
    /// active skin.  Clipping, overlay strokes, and animation are handled
    /// inside BallSkinView so the shop, home screen, and in-game view are
    /// guaranteed to show identical art for every skin.
    private var marbleView: some View {
        BallSkinView(skin: gameState.activeSkin, diameter: effectiveBallRadius * 2)
            .shadow(color: .black.opacity(0.55), radius: 4, x: 2, y: 5)
    }

    /// Bottom HUD — just the LEVEL X label.  The home button is rendered
    /// separately by `homeButtonOverlay` so it can sit ABOVE the Oops / Win
    /// overlays and remain tappable while those are showing.
    private func hud(safeBottom: CGFloat) -> some View {
        VStack {
            Spacer()
            Text(bottomLabelText)
                .font(.system(size: 12, weight: .ultraLight, design: .monospaced))
                .kerning(4)
                .foregroundStyle(Color(white: 0.40))
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.horizontal, 16)
                .padding(.bottom, max(safeBottom, 12) + 8)
        }
    }

    /// Bottom-HUD caption: the climb shows the level number; other modes show
    /// their own name (e.g. "ZEN GARDEN") since they aren't climb levels.
    private var bottomLabelText: String {
        if case .mainClimb = activeMode.progression {
            return "LEVEL \(gameState.currentLevel)"
        }
        if case .challengeTrack = activeMode.progression {
            return "\(activeMode.displayName.uppercased())  \(gameState.activeTrackLevel) / 100"
        }
        if case .oneShot = activeMode.progression {
            return "CHALLENGE  \(gameState.dailyChallengeIndex + 1) / \(gameState.todaysDailyChallenge.levelCount)"
        }
        return activeMode.displayName.uppercased()
    }

    /// Floating home button — always tappable, even when Oops / Win overlays
    /// are showing.  Rendered in its own layer so it sits on top.  Hidden
    /// during the one-time "Roll Along friend!" welcome moment so it doesn't
    /// compete for the player's attention.
    /// Whether this run's route is recorded: Adventure only.
    private var recordsRoute: Bool { activeMode.id == "climb" }

    /// Close the run's route at `end` (fractions of the playfield) and give
    /// the two properties to add to the run's event:
    ///   route       "x,y;x,y;…" — the marble's positions in order, each in
    ///               thousandths of the playfield's width and height;
    ///   route_step  seconds of play between two points (the last point is
    ///               the end of the run and may come sooner).
    /// Empty outside Adventure.
    private func finishedRoute(endingAt end: (x: Double, y: Double)) -> [String: AnyEncodable] {
        guard recordsRoute else { return [:] }
        routeLog.recorder.end(x: end.x, y: end.y)
        return [
            "route":      .string(routeLog.recorder.encoded),
            "route_step": .double(routeLog.recorder.step),
        ]
    }

    #if DEBUG
    /// Debug builds only — never compiled into a release build.  Small
    /// buttons that put the marble where tilt would have taken it.  Nothing
    /// else is faked: the game's own next tick sees the marble in a hole or
    /// on the goal and runs the real fall or the real clear, with the real
    /// analytics events, life, stars and coins.
    private func debugTiltStandIns(size: CGSize, safeTop: CGFloat) -> some View {
        VStack {
            HStack(spacing: 8) {
                Spacer()
                Button("Debug: fall") {
                    // The middle of the first hole, or just off the left edge
                    // when the level has no holes — both count as a fall.
                    let target: CGPoint
                    if let hole = effectiveLayout.holeRects.first {
                        target = CGPoint(x: hole.midX * size.width, y: hole.midY * size.height)
                    } else {
                        target = CGPoint(x: -4 * ballRadius, y: size.height / 2)
                    }
                    ball = Ball(position: target, velocity: .zero)
                }
                Button("Debug: coins") {
                    // Pick up every coin of this level, as rolling over
                    // them would.  They count when the level is finished.
                    for index in effectiveLayout.coins.indices
                    where !gameState.coinsCollected(for: gameState.currentLevel).contains(index) {
                        coinsPickedThisAttempt.insert(index)
                    }
                }
                Button("Debug: finish") {
                    ball = Ball(position: goalPoint(in: size), velocity: .zero)
                }
            }
            .font(.system(size: 12, weight: .bold, design: .rounded))
            .buttonStyle(.borderedProminent)
            .tint(.purple)
            .padding(.trailing, 14)
            .padding(.top, safeTop + 54)
            Spacer()
        }
    }
    #endif

    private func homeButtonOverlay(safeBottom: CGFloat) -> some View {
        VStack {
            Spacer()
            HStack {
                Button {
                    // Quitting an in-progress Challenge of the Day forfeits the
                    // day — confirm first so a stray tap can't cost the run.
                    if isDaily && !gameState.dailyChallengeSettledToday {
                        showDailyQuitConfirm = true
                    } else {
                        nav.goHome()
                    }
                } label: {
                    Image(systemName: "house.fill")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Color(white: 0.38))
                        .frame(width: 34, height: 34)
                        .background(
                            Circle()
                                .fill(Color(white: 1.0, opacity: 0.85))
                                .shadow(color: .black.opacity(0.18), radius: 5, y: 2)
                        )
                }
                .accessibilityLabel("Quit to home screen")
                .accessibilityHint(isDaily
                    ? "Leaving forfeits today's Challenge of the Day."
                    : "Returns to the main menu. No level progress is lost.")
                .confirmationDialog("Forfeit today's Challenge?",
                                    isPresented: $showDailyQuitConfirm,
                                    titleVisibility: .visible) {
                    Button("Quit & Forfeit", role: .destructive) {
                        gameState.failTodaysDailyChallenge()
                        nav.goHome()
                    }
                    Button("Keep Playing", role: .cancel) {}
                } message: {
                    Text("Leaving now ends your run — the Challenge of the Day will be marked failed until tomorrow.")
                }
                Spacer()
            }
            .padding(.leading, 22)
            .padding(.bottom, max(safeBottom, 12) + 8)
        }
    }

    /// Floating rake button (Zen Garden) — bottom-right mirror of the home
    /// button.  Gently smooths the sand: fades the groove out, wipes the
    /// trail, then restores full opacity so the next strokes draw crisp.
    /// Transparent full-garden gesture layer (Zen Garden, manual mode only).
    /// Holding the garden frees the ball to roll with tilt and clears the UI;
    /// releasing re-locks it.  When a prop is selected, a tap drops (or removes)
    /// that prop instead of rolling.
    private func zenInputLayer(size: CGSize) -> some View {
        Color.clear
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in
                        // Placing a prop: don't roll the ball.
                        guard zenPlacingItem == nil else { return }
                        if !zenTouching {
                            zenTouching = true
                            zenMenuOpen = false      // tuck the menu away while rolling
                            zenSubmenu  = .none
                        }
                    }
                    .onEnded { value in
                        if let item = zenPlacingItem {
                            placeOrRemoveZenProp(item, at: value.location, in: size)
                        } else {
                            zenTouching = false       // re-lock the ball
                        }
                    }
            )
    }

    /// Drop a prop at `location`, or remove an existing prop if the tap landed
    /// on one (so a tap toggles).
    private func placeOrRemoveZenProp(_ item: ZenItem, at location: CGPoint, in size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }
        let hitR: CGFloat = 28
        // Explicit types + broken-up sub-expressions: the single chained hypot
        // form below pushed the Swift type-checker over its per-expression time
        // budget on some machines (cascading "cannot find type" errors).
        let hit: (ZenDecoration) -> Bool = { d in
            let dx: CGFloat = d.pos.x * size.width  - location.x
            let dy: CGFloat = d.pos.y * size.height - location.y
            return hypot(dx, dy) < hitR
        }
        if let idx = zenDecorations.firstIndex(where: hit) {
            zenDecorations.remove(at: idx)
        } else {
            let frac = CGPoint(x: location.x / size.width, y: location.y / size.height)
            zenDecorations.append(ZenDecoration(item: item, pos: frac))
        }
        if gameState.hapticsEnabled { Haptics.soft() }
    }

    /// Bake one more sand segment into the persistent groove image.  The groove
    /// accumulates (never fades) so a running pattern fills the whole garden;
    /// "smooth sand" clears it.  Drawing only the NEW segment onto the prior
    /// image keeps this O(1) per frame.
    private func addSandPoint(_ p: CGPoint, size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }
        // (Re)start the canvas on a size change (rotation) or first use — keyed
        // on SIZE ONLY.  Also testing `sandAccumImage == nil` here deadlocked
        // the trail: while the image is still nil (before the very first stroke
        // is baked), every call re-nil'd `lastSandPoint`, so the `guard let
        // last` below always failed, the draw code never ran, and the image
        // stayed nil forever — the ball never left a mark.  `sandCanvasSize`
        // starts `.zero`, so the first real call still initialises here.
        if sandCanvasSize != size {
            sandCanvasSize = size
            sandAccumImage = nil
            lastSandPoint  = nil
        }
        guard let last = lastSandPoint else { lastSandPoint = p; return }
        let d = hypot(p.x - last.x, p.y - last.y)
        guard d > sandMinStep else { return }
        // Pen-up on big jumps (switching pattern, motif crossing centre) so we
        // don't draw a stray line across the garden.
        if d > 90 { lastSandPoint = p; return }

        let fmt = UIGraphicsImageRendererFormat.default()
        fmt.scale = 2            // retina-ish: crisp groove edges without the full 3× redraw cost
        fmt.opaque = false
        let img = UIGraphicsImageRenderer(size: size, format: fmt).image { rc in
            sandAccumImage?.draw(at: .zero)
            let cg = rc.cgContext
            cg.setLineCap(.round); cg.setLineJoin(.round)
            // OPAQUE strokes (alpha 1): each move bakes ONE short segment onto the
            // accumulating image, and consecutive round caps overlap at every
            // joint.  With translucent strokes that overlap stacks alpha into a
            // dark bead every few px, so the groove reads as a dotted/dashed
            // line.  Opaque colours (sitting just off the warm-sand bed
            // 0.90,0.78,0.55) overwrite instead of stacking, so the furrow is a
            // single continuous carved line.
            // Groove roughly as wide as the ball (Ø ≈ 36pt) so the trail reads
            // like the marble carved it.  The lane spacing is set wider to match,
            // so the broad grooves stay DISTINCT with a sand ridge between them.
            // Soft darker depression…
            cg.setStrokeColor(UIColor(red: 0.69, green: 0.55, blue: 0.29, alpha: 1.0).cgColor)
            cg.setLineWidth(26)
            cg.move(to: last); cg.addLine(to: p); cg.strokePath()
            // …with a crisp pale carved centre.
            cg.setStrokeColor(UIColor(red: 0.98, green: 0.93, blue: 0.79, alpha: 1.0).cgColor)
            cg.setLineWidth(6)
            cg.move(to: last); cg.addLine(to: p); cg.strokePath()
        }
        sandAccumImage = img
        lastSandPoint = p
    }

    /// Rake action — fade the sand groove away, then wipe it and restore
    /// opacity.  The ball keeps rolling throughout; its fresh marks draw at
    /// full strength once the wipe completes.
    private func smoothSand() {
        if gameState.hapticsEnabled { Haptics.soft() }
        withAnimation(.easeOut(duration: 0.45)) { sandClearFade = 0 }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
            trailMarks.clear()
            // Wipe the persistent groove image so the next strokes draw fresh.
            sandAccumImage = nil
            lastSandPoint  = nil
            sandClearFade = 1
        }
    }

    // MARK: - Lives HUD (top-left)

    /// 6-ball lives indicator with regen countdown.  Wrapped in TimelineView
    /// so the countdown ticks every second and `displayedLives` stays fresh
    /// without us having to manually call `commitRegen` on a timer.
    private func livesHUDOverlay(safeTop: CGFloat) -> some View {
        TimelineView(.periodic(from: .now, by: 1.0)) { _ in
            // One marble + the TOTAL life count (regen bar + purchased
            // reserve), colour-coded by state.  The countdown to the next
            // free life sits beside it whenever the regen bar isn't full.
            // Diamond Balls owners see a diamond marble + ∞.
            let unlimited = gameState.unlimitedLives
            let regen     = gameState.displayedLives
            let total     = gameState.totalLives

            HStack(spacing: 6) {
                lifeIcon(filled: true, gold: unlimited)

                if unlimited {
                    Image(systemName: "infinity")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(Self.diamondLifeGradient)
                } else {
                    Text("\(total)")
                        .font(.system(size: 15, weight: .bold, design: .rounded))
                        .foregroundStyle(Self.livesCountColor(regen: regen, total: total))
                        .monospacedDigit()

                    if let secs = gameState.timeToNextLife() {
                        HStack(spacing: 3) {
                            Image(systemName: "clock")
                                .font(.system(size: 10, weight: .semibold))
                            Text(Self.mmss(secs))
                                .font(.system(size: 12, weight: .semibold, design: .rounded))
                                .monospacedDigit()
                        }
                        .foregroundStyle(Color(white: 0.62))
                        .padding(.leading, 2)
                    }
                }
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 6)
            .background(
                Capsule().fill(Color.black.opacity(0.35))
                    .overlay(Capsule().stroke(Color.white.opacity(0.12), lineWidth: 0.8))
            )
            .padding(.leading, 16)
            // Clear the status bar / Dynamic Island (min 50pt, per earlier runs).
            .padding(.top, max(safeTop + 4, 50))
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(livesAccessibilityLabel)
        }
    }

    /// Challenge-of-the-Day attempts HUD — a top-left capsule of pips showing
    /// the free attempts remaining on the current sub-level.  No real lives are
    /// ever at stake in the CotD, so this stands in for the lives HUD.
    private func dailyAttemptsHUDOverlay(safeTop: CGFloat) -> some View {
        let total = GameState.dailyChallengeAttemptsPerLevel
        let left  = gameState.dailyChallengeAttemptsLeft
        return HStack(spacing: 6) {
            Image(systemName: "bolt.fill")
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(Color(red: 0.99, green: 0.63, blue: 0.20))
            HStack(spacing: 5) {
                ForEach(0..<total, id: \.self) { i in
                    Circle()
                        .fill(i < left
                              ? Color(red: 0.99, green: 0.63, blue: 0.20)
                              : Color(white: 0.28))
                        .frame(width: 9, height: 9)
                }
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 6)
        .background(
            Capsule().fill(Color.black.opacity(0.35))
                .overlay(Capsule().stroke(Color.white.opacity(0.12), lineWidth: 0.8))
        )
        .padding(.leading, 16)
        .padding(.top, max(safeTop + 4, 50))
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(left) of \(total) attempts left on this Challenge level.")
    }

    /// "M:SS" for a seconds interval (the lives regen countdown).
    private static func mmss(_ secs: TimeInterval) -> String {
        let s = max(0, Int(secs.rounded()))
        return String(format: "%d:%02d", s / 60, s % 60)
    }

    // MARK: - Coin Pit live HUD

    /// The Coin Pit round HUD: a top-center pill showing the seconds left and
    /// the running haul (coins caught / target).  The countdown is driven on a
    /// 1-second cadence; the score updates instantly because `coinPitScore` is
    /// observed @State.  Dormant outside the Coin Pit (gated by the caller).
    private func coinPitHUDOverlay(safeTop: CGFloat) -> some View {
        TimelineView(.periodic(from: .now, by: 1.0)) { context in
            let target = coinPitEffectiveTarget ?? 0
            // Show the full bought duration until the first tick arms the
            // clock, then the live remaining time (never negative).
            let remaining: TimeInterval = {
                guard let deadline = coinPitDeadline else { return coinPitStakedDuration }
                return max(0, deadline.timeIntervalSince(context.date))
            }()
            let urgent = remaining <= 5

            HStack(spacing: 12) {
                // Countdown — turns warm red in the closing seconds.
                HStack(spacing: 5) {
                    Image(systemName: "clock.fill")
                        .font(.system(size: 13, weight: .bold))
                    Text(Self.formatCountdown(remaining))
                        .font(.system(size: 17, weight: .bold, design: .rounded))
                        .monospacedDigit()
                }
                .foregroundStyle(urgent ? Color(red: 1.00, green: 0.42, blue: 0.38) : .white)

                Capsule()
                    .fill(Color.white.opacity(0.25))
                    .frame(width: 1, height: 16)

                // Haul so far (plus the coin multiplier when one was staked).
                HStack(spacing: 5) {
                    CoinIcon(size: 16)
                    Text("\(coinPitScore)/\(target)")
                        .font(.system(size: 17, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.white)
                    if coinPitStakedMultiplier > 1 {
                        Text("×\(coinPitStakedMultiplier)")
                            .font(.system(size: 13, weight: .black, design: .rounded))
                            .foregroundStyle(Color(red: 1.00, green: 0.82, blue: 0.28))
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 9)
            .background(
                Capsule()
                    .fill(Color.black.opacity(0.32))
                    .overlay(Capsule().stroke(Color.white.opacity(0.10), lineWidth: 1))
            )
            .padding(.top, max(safeTop + 4, 50))
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(
                "\(Int(ceil(remaining))) seconds left. "
                + "\(coinPitScore) of \(target) coins caught."
            )
        }
    }

    private var livesAccessibilityLabel: String {
        if gameState.unlimitedLives {
            return "Unlimited lives."
        }
        let regen   = gameState.displayedLives
        let reserve = gameState.purchasedLives
        var label = "\(regen) of \(GameState.livesMax) lives."
        if reserve > 0 {
            label += " Plus \(reserve) in reserve."
        }
        if let next = gameState.timeToNextLife() {
            label += " Next life in \(Self.formatCountdown(next))."
        }
        return label
    }

    /// One life slot.  Three modes (matches HomeView.marbleIcon so the
    /// two HUDs look identical):
    ///   • `filled == true`   → full gradient fill with highlight + shadow
    ///   • `partialFill > 0`  → bottom-aligned partial fill clipped to the
    ///                          circle silhouette (regen progress)
    ///   • neither            → hollow grey outline
    @ViewBuilder
    private func lifeIcon(
        filled:      Bool,
        gold:        Bool,
        partialFill: Double = 0,
        size:        CGFloat = 13
    ) -> some View {
        ZStack {
            Circle()
                .stroke(Color(white: 0.40).opacity(0.7), lineWidth: 0.9)
                .frame(width: size, height: size)

            if filled {
                Circle()
                    .fill(gold ? Self.diamondLifeGradient : Self.redLifeGradient)
                    .frame(width: size, height: size)
                    .overlay(
                        Circle()
                            .fill(Color.white.opacity(0.55))
                            .frame(width: size * 0.28, height: size * 0.28)
                            .offset(x: -size * 0.18, y: -size * 0.18)
                    )
                    .overlay(
                        Circle().stroke(Color.black.opacity(0.40), lineWidth: 0.6)
                    )
                    .shadow(color: Color.black.opacity(0.22), radius: 1.5, y: 1)
            } else if partialFill > 0 {
                Circle()
                    .fill(gold ? Self.diamondLifeGradient : Self.redLifeGradient)
                    .frame(width: size, height: size)
                    .clipShape(BottomFillRect(fraction: partialFill))
            }
        }
        .frame(width: size, height: size)
    }

    /// Count colour for the lives pill (matches HomeView.livesCountColor so
    /// the two pills read identically): red at 0 total, orange at ≤3 total,
    /// yellow while running on the purchased reserve (regen bar dry), white
    /// while regenerative lives remain.
    private static func livesCountColor(regen: Int, total: Int) -> Color {
        if total <= 0 { return Color(red: 0.95, green: 0.36, blue: 0.36) }
        if total <= 3 { return Color(red: 0.99, green: 0.63, blue: 0.20) }
        if regen <= 0 { return Color(red: 1.00, green: 0.83, blue: 0.25) }
        return .white
    }

    private static let redLifeGradient = LinearGradient(
        colors: [
            Color(red: 1.00, green: 0.32, blue: 0.32),
            Color(red: 0.78, green: 0.14, blue: 0.14),
        ],
        startPoint: .top, endPoint: .bottom
    )
    /// The "diamond" marble gradient — Diamond Balls (unlimited lives).  Cool
    /// white→cyan, matching the home lives pill so the indestructible-ball
    /// iconography reads the same everywhere (HUD, Out of Lives, Get Lives).
    private static let diamondLifeGradient = LinearGradient(
        colors: [
            Color(red: 0.86, green: 0.96, blue: 1.00),
            Color(red: 0.48, green: 0.74, blue: 0.97),
        ],
        startPoint: .top, endPoint: .bottom
    )

    private static func formatCountdown(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(ceil(seconds)))
        return String(format: "%d:%02d", s / 60, s % 60)
    }

    // MARK: - Spawn-lock "Tap to start" overlay

    /// Hint shown while the spawn-lock is engaged.  Tap anywhere inside
    /// the arena to advance.  The text changes during the L1 phased
    /// tutorial to introduce concepts one at a time; every other lock
    /// shows the standard "Tap to start".
    ///
    /// The view sits in front of the play area and grabs taps so the
    /// player can begin without targeting any specific control.  Home
    /// button is rendered above this overlay so it stays tappable.
    /// The large prompt is for the plain "Tap to start" only, not the long
    /// level-1 tutorial sentences.
    private var bigStartHint: Bool { waitsForTapToStart && tutorialPhase == .notTutorial }

    private var tapToStartOverlay: some View {
        ZStack {
            // Full-screen invisible tap target — release the lock on
            // any tap inside the play area.
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture { releaseSpawnLock() }

            // Hint pill anchored near the bottom of the safe area.
            VStack {
                Spacer()
                HStack(spacing: 8) {
                    // Bigger when the level is waiting on the tap (Tap to
                    // Start), so the prompt cannot be missed.
                    Image(systemName: "hand.tap.fill")
                        .font(.system(size: bigStartHint ? 20 : 15, weight: .semibold))
                    Text(tapToStartHintText)
                        .font(.system(size: bigStartHint ? 20 : 15, weight: .semibold, design: .rounded))
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 18)
                .padding(.vertical, 10)
                .background(
                    Capsule()
                        .fill(Color(white: 0.14))
                        .overlay(
                            Capsule().stroke(Color(white: 0.30), lineWidth: 0.8)
                        )
                )
                // Gentle pulse to draw the eye without being noisy.
                .symbolEffect(.pulse, options: .repeating)
                .padding(.horizontal, 24)
                .padding(.bottom, 160)   // clear of the home button
            }
            .allowsHitTesting(false)     // taps fall through to Color.clear above
        }
        .transition(.opacity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(tapToStartHintText)
    }

    /// Hint text driven by tutorial phase.  L1 first-time-play
    /// progresses through three explanatory phrases; every other state
    /// (replays, L2+, post-tutorial respawn) shows the brief "Tap to
    /// start" prompt.
    private var tapToStartHintText: String {
        switch tutorialPhase {
        case .introHint:
            return "Hold your phone flat. Tap to start the level."
        case .showCoinsHint:
            return "Tilt your phone to roll the ball. Tap to continue."
        case .showHoleHint:
            return "Avoid the hole, if you fall in you lose a life. Reach the target to pass the level. Tap to continue."
        default:
            return "Tap to start"
        }
    }

    /// Release the spawn lock immediately and start the play timer.
    /// Idempotent — calling when no lock is active is a no-op.
    ///
    /// Also drives the L1 tutorial state machine: dismissing each hint
    /// advances to the next phase.  Some advancements relock the ball
    /// straight away (the next hint is queued behind another lock).
    private func releaseSpawnLock() {
        guard spawnLockUntil != nil else { return }
        spawnLockUntil = nil
        levelStartTime = .now

        switch tutorialPhase {
        case .introHint:
            // Phase 0 → 1: empty map, ball free, schedule the coins hint.
            tutorialPhase = .freeRoaming
            scheduleAdvanceToCoinsHint()
        case .showCoinsHint:
            // Phase 2: coins exist, ball free to collect them.
            tutorialPhase = .collectingCoins
        case .showHoleHint:
            // Phase 3: full layout with hole, normal play begins.
            tutorialPhase = .playing
        default:
            break
        }
    }

    /// Lock the ball at its current position with an indefinite spawn
    /// lock — the player must tap to continue.  Used by the L1 tutorial
    /// when revealing the next stage of the layout (coins, then hole).
    private func tutorialLock() {
        spawnLockUntil = .distantFuture
    }

    /// Transition into the "coins available" hint state.  Called ~1.5s
    /// after the player dismisses the intro hint.
    private func enterShowCoinsHint() {
        guard tutorialPhase == .freeRoaming else { return }
        tutorialPhase = .showCoinsHint
        tutorialLock()
    }

    /// Transition into the "hole exists, avoid it" hint state.  Called
    /// the moment the player picks up their third tutorial coin.  The
    /// tutorial re-triggers from `spawnBall` based on `time(for: 1) ==
    /// nil`, so a player who bails after banking but before clearing
    /// will see the tutorial again next time — the spawnBall path
    /// wipes any banked-but-unclaimed L1 coin state so the Phase 2
    /// pickup flow starts fresh.
    private func enterShowHoleHint() {
        guard tutorialPhase == .collectingCoins else { return }
        tutorialPhase = .showHoleHint
        tutorialLock()
    }

    /// Sleeps ~1.5s on the main actor, then advances `.freeRoaming`
    /// into `.showCoinsHint`.  Cancellation-safe: if the phase has
    /// shifted (e.g. the player navigated home) the advancement is
    /// silently dropped.
    private func scheduleAdvanceToCoinsHint() {
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            enterShowCoinsHint()
        }
    }

    // MARK: - Out of lives overlay

    /// Centred lives-status pill used inside the out-of-lives overlay.
    /// Visually identical to the home-screen lives pill so the player
    /// gets a consistent read of their state regardless of context.
    private var outOfLivesMarbleRow: some View {
        let unlimited     = gameState.unlimitedLives
        let filledMarbles = unlimited ? GameState.livesMax
                                      : min(gameState.displayedLives, GameState.livesMax)
        let reserve       = unlimited ? 0 : gameState.purchasedLives
        let regen         = unlimited ? nil : gameState.regenProgress()

        return HStack(spacing: 6) {
            ForEach(0..<GameState.livesMax, id: \.self) { i in
                let isFilled = i < filledMarbles
                let partial: Double = (!isFilled
                                       && i == filledMarbles
                                       && regen != nil) ? (regen ?? 0) : 0
                lifeIcon(
                    filled:      isFilled,
                    gold:        unlimited,
                    partialFill: partial,
                    size:        20
                )
            }
            if unlimited {
                Image(systemName: "infinity")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(Self.diamondLifeGradient)
                    .padding(.leading, 2)
            } else if reserve > 0 {
                // Reserve count in the same yellow as the pill's
                // running-on-reserve state, so the colour language sticks.
                Text("+\(reserve)")
                    .font(.system(size: 14, weight: .bold, design: .rounded))
                    .foregroundStyle(Color(red: 1.00, green: 0.83, blue: 0.25))
                    .padding(.leading, 2)
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 6)
        .background(
            Capsule()
                .fill(Color(white: 0.14))
                .overlay(
                    Capsule().stroke(Color(white: 0.28), lineWidth: 0.8)
                )
        )
    }

    private var outOfLivesOverlay: some View {
        outOfLivesContent
            // With no ad ready and none loading, start a load as the screen
            // appears, so "Watch ad" is ready by the time it is tapped.
            .onAppear { ads.loadIfNeeded() }
    }

    private var outOfLivesContent: some View {
        TimelineView(.periodic(from: .now, by: 1.0)) { _ in
            ZStack {
                Color.black.opacity(0.78).ignoresSafeArea()

                VStack(spacing: 22) {
                    Spacer()

                    VStack(spacing: 6) {
                        Text("Out of Lives")
                            .font(.system(size: 36, weight: .black, design: .rounded))
                            .foregroundStyle(.white)
                        Text("Lives refill 1 every 6 minutes.")
                            .font(.system(size: 14, weight: .regular, design: .rounded))
                            .foregroundStyle(Color(white: 0.70))
                    }

                    // Identical to the home pill — 20pt marbles, 6pt
                    // spacing, regen progress shown as a bottom-up
                    // partial fill on the next-empty marble, reserve
                    // "+N" or unlimited ∞ trailing.  Capsule background
                    // matches the home/coin pill aesthetic.
                    outOfLivesMarbleRow

                    Spacer()

                    VStack(spacing: 10) {
                        // Play Now appears when a regen tick, ad, or purchase
                        // has put any life back in reach (regen or reserve).
                        if gameState.totalLives > 0 {
                            Button {
                                gameState.commitRegen()
                                withAnimation(.easeInOut(duration: 0.28)) {
                                    showOutOfLives = false
                                }
                                spawnBall(in: arenaSize)
                            } label: {
                                Text("Play Now")
                                    .font(.system(size: 19, weight: .bold, design: .rounded))
                                    .foregroundStyle(.black)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 14)
                                    .background(
                                        RoundedRectangle(cornerRadius: 16)
                                            .fill(Color.white)
                                    )
                            }
                        }

                        // Watch ad — grants exactly 1 life on completion.  No
                        // cap on stockpile.  Pre-loaded at app launch and after
                        // every dismissal so the tap is instant.
                        Button {
                            guard !adInFlight else { return }
                            if !ads.isReady {
                                // No ad cached — start a load (a no-op if one
                                // is already running) and surface a soft retry
                                // message.  `ads.isReady` is published, so the
                                // next tap works as soon as the ad arrives.
                                ads.loadIfNeeded()
                                showAdNotReadyAlert = true
                                AnalyticsClient.shared.track("ad_watch_tap_not_ready")
                                return
                            }
                            adInFlight = true
                            AnalyticsClient.shared.track("ad_watch_tap")
                            ads.showRewarded { _ in
                                adInFlight = false
                                // Lives are granted inside AdManager's reward
                                // handler — no extra plumbing needed here.
                                // If the ad earned a reward, the purchased
                                // reserve already bumped; the regen / Play Now
                                // button path can resume naturally.
                            }
                        } label: {
                            HStack(spacing: 8) {
                                if adInFlight {
                                    ProgressView()
                                        .progressViewStyle(.circular)
                                        .tint(Color(white: 0.92))
                                } else {
                                    Image(systemName: "play.rectangle.fill")
                                }
                                Text(adInFlight ? "Loading…" : "Watch ad — +1 life")
                            }
                            .font(.system(size: 16, weight: .semibold, design: .rounded))
                            .foregroundStyle(Color(white: 0.92))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 13)
                            .background(
                                RoundedRectangle(cornerRadius: 16)
                                    .fill(Color(white: 0.18))
                            )
                        }
                        .disabled(adInFlight)
                        .alert("Ad not ready yet", isPresented: $showAdNotReadyAlert) {
                            Button("OK", role: .cancel) { }
                        } message: {
                            Text("Give it a few seconds and try again — the next ad is loading in the background.")
                        }

                        // Buy lives — opens the StoreKit-backed purchase sheet.
                        Button {
                            showBuyLivesSheet = true
                            AnalyticsClient.shared.track("buy_lives_sheet_opened")
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "cart.fill")
                                Text("Buy lives")
                            }
                            .font(.system(size: 16, weight: .semibold, design: .rounded))
                            .foregroundStyle(.black)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 13)
                            .background(
                                RoundedRectangle(cornerRadius: 16)
                                    .fill(.white)
                            )
                        }

                        Button {
                            withAnimation(.easeInOut(duration: 0.28)) { showOutOfLives = false }
                            nav.goHome()
                        } label: {
                            Text("Quit to Home")
                                .font(.system(size: 15, weight: .medium, design: .rounded))
                                .foregroundStyle(Color(red: 0.95, green: 0.36, blue: 0.36))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 11)
                        }
                    }
                    .padding(.horizontal, 32)
                    .padding(.bottom, 40)
                }
                .padding(.horizontal, 24)
            }
        }
        .sheet(isPresented: $showBuyLivesSheet) {
            BuyLivesSheet()
        }
        .transition(.opacity)
        // S2-T2: an out-of-lives run end — drain any trophies earned on the
        // final life at this result screen (design.md §6 "out-of-lives").
        // Harmless when reached from the zero-lives spawn guard (nothing
        // pending, no run was active).
        .onAppear { gameState.endTrophyRun() }
    }

    /// "Better Luck Tomorrow" — the Challenge of the Day is failed once the
    /// player burns all their attempts on a sub-level.  No reward, no retry;
    /// the hub banner greys out until tomorrow's challenge rotates in.
    private var dailyFailedOverlay: some View {
        ZStack {
            Color.black.opacity(0.82).ignoresSafeArea()
            VStack(spacing: 22) {
                Spacer()
                VStack(spacing: 12) {
                    Image(systemName: "moon.zzz.fill")
                        .font(.system(size: 46, weight: .bold))
                        .foregroundStyle(Color(white: 0.55))
                    Text("Better Luck Tomorrow")
                        .font(.system(size: 30, weight: .black, design: .rounded))
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                    Text("You're out of attempts for today's Challenge of the Day. A fresh one rolls in tomorrow.")
                        .font(.system(size: 15, weight: .regular, design: .rounded))
                        .foregroundStyle(Color(white: 0.70))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 30)
                }
                Spacer()
                Button {
                    withAnimation(.easeInOut(duration: 0.28)) { showDailyFailed = false }
                    nav.goHome()
                } label: {
                    Text("Back to Home")
                        .font(.system(size: 19, weight: .bold, design: .rounded))
                        .foregroundStyle(.black)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .background(RoundedRectangle(cornerRadius: 16).fill(Color.white))
                }
                .padding(.horizontal, 32)
                .padding(.bottom, 40)
            }
            .padding(.horizontal, 24)
        }
        .transition(.opacity)
    }

    private var oopsOverlay: some View {
        // The Challenge of the Day shows the free attempts that remain so the
        // player feels the stakes (3 per sub-level); every other mode just
        // nudges them to retry.
        let attemptsLeft = gameState.dailyChallengeAttemptsLeft
        return ZStack {
            Color.black.opacity(0.52).ignoresSafeArea()
            VStack(spacing: 18) {
                Text("Oops!")
                    .font(.system(size: 58, weight: .black, design: .rounded))
                    .foregroundStyle(.white)
                if isDaily {
                    Text("\(attemptsLeft) attempt\(attemptsLeft == 1 ? "" : "s") left — tap to try again")
                        .font(.system(size: 18, weight: .semibold, design: .rounded))
                        .foregroundStyle(attemptsLeft == 1
                                         ? Color(red: 0.98, green: 0.55, blue: 0.35)
                                         : Color(white: 0.85))
                        .multilineTextAlignment(.center)
                } else {
                    Text("Tap to try again")
                        .font(.system(size: 18, weight: .regular, design: .rounded))
                        .foregroundStyle(Color(white: 0.78))
                }
            }
        }
        .onTapGesture {
            spawnBall(in: arenaSize)
        }
        .transition(.opacity)
        // S2-T2: the run ended in a fall — surface any trophies earned this
        // run at the result screen, coalesced (design.md §6 lists "fell" as a
        // run-end surface).  A retry re-arms the queue via `spawnBall`.
        .onAppear { gameState.endTrophyRun() }
    }

    private var winOverlay: some View {
        ZStack {
            Color.black.opacity(0.62).ignoresSafeArea()

            VStack(spacing: 26) {
                VStack(spacing: 6) {
                    Text("Level Clear!")
                        .font(.system(size: 44, weight: .black, design: .rounded))
                        .foregroundStyle(Color(red: 0.25, green: 0.90, blue: 0.45))
                    if lastClearedIsNewBestStars && lastClearedStars > 1 {
                        Text("New best!")
                            .font(.system(size: 14, weight: .semibold, design: .rounded))
                            .foregroundStyle(Color(red: 1.00, green: 0.84, blue: 0.30))
                            .padding(.top, 2)
                    }
                }

                // Stars — only modes that score on stars surface this row.
                if activeMode.showsStars {
                    HStack(spacing: 14) {
                        ForEach(0..<3) { i in
                            Image(systemName: i < lastClearedStars ? "star.fill" : "star")
                                .font(.system(size: 38, weight: .bold))
                                .foregroundStyle(
                                    i < lastClearedStars
                                        ? Color(red: 1.00, green: 0.84, blue: 0.30)
                                        : Color(white: 0.30)
                                )
                                .shadow(color: i < lastClearedStars
                                        ? Color(red: 1.00, green: 0.84, blue: 0.30).opacity(0.5)
                                        : .clear,
                                        radius: 8)
                        }
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("\(lastClearedStars) of 3 stars earned")
                }

                // Time + personal best — only timed modes show the clock.
                if activeMode.showsTimer {
                    VStack(spacing: 4) {
                        Text(String(format: "%.2fs", lastClearedTime))
                            .font(.system(size: 22, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.white)
                        if let best = gameState.time(for: gameState.currentLevel),
                           best < lastClearedTime + 0.001 {
                            // Only show "Best" if it's actually different from the
                            // current run, otherwise we'd just be repeating.
                            let isNewBest = abs(best - lastClearedTime) < 0.01
                            Text(isNewBest
                                 ? "New best!"
                                 : String(format: "Best  %.2fs", best))
                                .font(.system(size: 12, weight: .medium, design: .monospaced))
                                .foregroundStyle(
                                    isNewBest
                                        ? Color(red: 1.00, green: 0.84, blue: 0.30)
                                        : Color(white: 0.55)
                                )
                        }
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(
                        String(format: "Completed in %.2f seconds.", lastClearedTime)
                        + (gameState.time(for: gameState.currentLevel).map {
                            String(format: " Best %.2f seconds.", $0)
                        } ?? "")
                    )
                }

                // The Challenge of the Day has no coins on its maps and never
                // talks coins on its clear screens — show gauntlet progress
                // instead.  The 30-coin reward is granted silently on full
                // completion and surfaced on the hub banner, not here.
                if isDaily {
                    Text("Level \(gameState.dailyChallengeIndex + 1) of \(gameState.todaysDailyChallenge.levelCount)")
                        .font(.system(size: 15, weight: .semibold, design: .rounded))
                        .foregroundStyle(Color(white: 0.78))
                        .accessibilityLabel("Level \(gameState.dailyChallengeIndex + 1) of \(gameState.todaysDailyChallenge.levelCount).")
                } else {
                    // Coins row — shows all 3 pickup slots.  Collected this
                    // attempt → full detailed CoinIcon (same graphic as the
                    // home pill / shop / in-game coin face); not collected →
                    // hollow grey outline so the slot still reads as "a coin
                    // is here".
                    HStack(spacing: 10) {
                        ForEach(0..<3) { i in
                            if lastClearedCoinIndices.contains(i) {
                                CoinIcon(size: 26)
                                    .shadow(color: Color(red: 0.93, green: 0.65, blue: 0.10).opacity(0.45),
                                            radius: 6)
                            } else {
                                Circle()
                                    .stroke(Color(white: 0.30), lineWidth: 1.4)
                                    .frame(width: 26, height: 26)
                            }
                        }
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("\(lastClearedCoinIndices.count) of 3 coins collected")

                    // Coin reward earned this run
                    if lastClearedCoinReward > 0 {
                        HStack(spacing: 6) {
                            Image(systemName: "plus")
                                .font(.system(size: 13, weight: .bold))
                            Text("\(lastClearedCoinReward) coins")
                                .font(.system(size: 16, weight: .bold, design: .rounded))
                        }
                        .foregroundStyle(Color(red: 1.00, green: 0.84, blue: 0.30))
                        .accessibilityLabel("Plus \(lastClearedCoinReward) coins earned.")
                    }
                    if lastClearedFullClearBonus > 0 && activeMode.id == "climb" {
                        Text("Fully cleared! +\(lastClearedFullClearBonus) bonus included")
                            .font(.system(size: 13, weight: .semibold, design: .rounded))
                            .foregroundStyle(Color(red: 1.00, green: 0.84, blue: 0.30).opacity(0.85))
                    }
                }

                // Actions
                VStack(spacing: 12) {
                    // Primary advance button.  The Challenge of the Day is a
                    // one-shot gauntlet, so on its final sub-level the button
                    // reads "Finish" (which banks the day + pops home) and the
                    // Levels/Replay row is hidden — you don't replay a CotD.
                    let dailyIsLastLevel = isDaily
                        && gameState.dailyChallengeIndex >= gameState.todaysDailyChallenge.levelCount - 1
                    Button { advanceFromLevelClear() } label: {
                        // On the last level of the Adventure pack there is no
                        // next level; the button opens the level selector.
                        let packIsDone = activeMode.id == "climb" && gameState.isOnLastLevel
                        let packLabel = gameState.endRoomDue != nil ? "Continue" : "All Levels"
                        Text(dailyIsLastLevel ? "Finish" : (packIsDone ? packLabel : "Next Level"))
                            .font(.system(size: 21, weight: .bold, design: .rounded))
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 15)
                            .background(
                                RoundedRectangle(cornerRadius: 18)
                                    .fill(Color(red: 0.20, green: 0.78, blue: 0.38))
                            )
                    }
                    if !isDaily {
                        HStack(spacing: 12) {
                            // Levels button — LEFT.  Takes the player to the Level
                            // Select grid (not home).  Goes via the Navigator so
                            // the path is correctly reset.
                            Button { nav.goToLevels() } label: {
                                Text("Levels")
                                    .font(.system(size: 17, weight: .semibold, design: .rounded))
                                    .foregroundStyle(Color(white: 0.85))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 13)
                                    .background(
                                        RoundedRectangle(cornerRadius: 16)
                                            .fill(Color(white: 0.20))
                                    )
                            }
                            // Replay button — RIGHT.  Re-runs the current level
                            // without leaving BallGameView.
                            Button { spawnBall(in: arenaSize) } label: {
                                Text("Replay")
                                    .font(.system(size: 17, weight: .semibold, design: .rounded))
                                    .foregroundStyle(Color(white: 0.85))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 13)
                                    .background(
                                        RoundedRectangle(cornerRadius: 16)
                                            .fill(Color(white: 0.20))
                                    )
                            }
                        }
                    }
                }
                .padding(.horizontal, 32)
                .padding(.top, 6)
            }
            .padding(.horizontal, 24)
        }
        .transition(.opacity)
        // S2-T2: the run ended in a clear — drain any trophies this run
        // earned into one coalesced banner (design.md §6 "coalesced at run
        // end").  Called from the overlay's appearance, never during play.
        .onAppear { gameState.endTrophyRun() }
    }

    // MARK: - Coin Pit payout screen
    //
    // Shown when a Coin Pit round ends (target reached or time up).  Presents
    // the haul and offers another round or a trip home.  "Play Again" re-runs
    // spawnBall, whose reset block clears the round state for a fresh start;
    // the new round's clock arms only once the player taps to begin.
    private var coinPitPayoutOverlay: some View {
        let target  = coinPitEffectiveTarget ?? 0
        let perfect = target > 0 && coinPitScore >= target
        // ×2 buy retroactively credits already-caught coins, so every catch is
        // worth the multiplier — this simple formula stays exact.
        let banked  = coinPitScore * coinPitPayoutPerCoin * max(1, coinPitStakedMultiplier)

        return ZStack {
            Color.black.opacity(0.72).ignoresSafeArea()

            VStack(spacing: 26) {
                VStack(spacing: 6) {
                    Text(perfect ? "Pit Cleared!" : "Time!")
                        .font(.system(size: 44, weight: .black, design: .rounded))
                        .foregroundStyle(Color(red: 1.00, green: 0.82, blue: 0.28))
                    Text(perfect ? "You caught every coin."
                                 : "Nice haul — grab the rest next time.")
                        .font(.system(size: 14, weight: .semibold, design: .rounded))
                        .foregroundStyle(Color(white: 0.65))
                }

                // The haul — a big coin and the count caught.
                HStack(spacing: 12) {
                    CoinIcon(size: 46)
                        .shadow(color: Color(red: 0.93, green: 0.65, blue: 0.10).opacity(0.5),
                                radius: 10)
                    Text("\(coinPitScore)")
                        .font(.system(size: 56, weight: .black, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.white)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("You caught \(coinPitScore) of \(target) coins.")

                Text("+\(banked) coins banked")
                    .font(.system(size: 16, weight: .bold, design: .rounded))
                    .foregroundStyle(Color(red: 1.00, green: 0.84, blue: 0.30))
                    .accessibilityLabel("Plus \(banked) coins banked.")

                // Remaining stake — Play Again leads back to the stake
                // screen, which handles the out-of-tickets case itself.
                HStack(spacing: 5) {
                    Image(systemName: "ticket.fill")
                        .font(.system(size: 12, weight: .bold))
                    Text("\(gameState.tickets) ticket\(gameState.tickets == 1 ? "" : "s") left")
                        .font(.system(size: 13, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                }
                .foregroundStyle(Color(white: 0.65))

                // Actions
                VStack(spacing: 12) {
                    Button { spawnBall(in: arenaSize) } label: {
                        Text("Play Again")
                            .font(.system(size: 21, weight: .bold, design: .rounded))
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 15)
                            .background(
                                RoundedRectangle(cornerRadius: 18)
                                    .fill(Color(red: 1.00, green: 0.70, blue: 0.20))
                            )
                    }
                    ResultShareButton(result: ShareableResult(
                        mode: "Gold Rush",   // the coin-pit mode is DISPLAYED as Gold Rush
                        headline: "\(coinPitScore) coins",
                        subtitle: perfect ? "Cleared the pit 💰" : "\(coinPitScore) of \(target)",
                        skin: gameState.activeSkin,
                        trail: gameState.equippedTrail,
                        won: perfect))
                    Button { nav.goHome() } label: {
                        Text("Home")
                            .font(.system(size: 17, weight: .semibold, design: .rounded))
                            .foregroundStyle(Color(white: 0.85))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 13)
                            .background(
                                RoundedRectangle(cornerRadius: 16)
                                    .fill(Color(white: 0.20))
                            )
                    }
                }
                .padding(.horizontal, 32)
                .padding(.top, 6)
            }
            .padding(.horizontal, 24)
        }
        .transition(.opacity)
        // S2-T2: Coin Pit's only end screen — drain the run's trophies here
        // (the Coin Pit round is a `beginTrophyRun`-armed run like any other).
        .onAppear { gameState.endTrophyRun() }
    }

    // MARK: - Gold Rush in-round ×2 boost

    /// The only mid-round upsell: `CoinPayouts.goldRushBoostTicketCost` (10)
    /// tickets to double your coins for the
    /// rest of the round.  Buying it retroactively doubles everything caught so
    /// far (one extra payout of the current haul), then `coinPitStakedMultiplier`
    /// makes every later catch worth ×2.  Disappears once bought (the HUD then
    /// shows the ×2 badge), and greys out when you can't afford it.
    @ViewBuilder
    private var coinPitDoubleButton: some View {
        if coinPitStakedMultiplier == 1 {
            let canAfford = gameState.tickets >= CoinPayouts.goldRushBoostTicketCost
            Button {
                guard coinPitStakedMultiplier == 1,
                      gameState.spendTickets(CoinPayouts.goldRushBoostTicketCost) else { return }
                gameState.addCoins(coinPitScore * coinPitPayoutPerCoin)   // back-pay the haul
                coinPitStakedMultiplier = 2
                // High Roller counts everything staked on this ONE round:
                // its time blocks plus this boost.
                gameState.recordCoinPitRoundStaked(
                    tickets: coinPitTimeTicketsStaked * CoinPayouts.goldRushTicketCost
                           + CoinPayouts.goldRushBoostTicketCost)
                fireCoinPickup()
                AnalyticsClient.shared.track("goldrush_double_bought",
                    properties: ["score_at_buy": .int(coinPitScore)])
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "sparkles")
                    Text("×2 Coins").fontWeight(.heavy)
                    HStack(spacing: 3) {
                        Image(systemName: "ticket.fill").font(.system(size: 11))
                        Text("\(CoinPayouts.goldRushBoostTicketCost)").fontWeight(.bold)
                    }
                    .opacity(0.8)
                }
                .font(.system(size: 16, weight: .bold, design: .rounded))
                .foregroundStyle(.black)
                .padding(.horizontal, 18)
                .padding(.vertical, 11)
                .background(Capsule().fill(canAfford
                    ? Color(red: 1.00, green: 0.82, blue: 0.28)
                    : Color(white: 0.45)))
                .shadow(color: .black.opacity(0.30), radius: 6, y: 2)
            }
            .buttonStyle(.plain)
            .disabled(!canAfford)
            .opacity(canAfford ? 1 : 0.6)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
            .padding(.bottom, 40)
        }
    }

    // MARK: - Gold Rush stake overlay (ticket economy)

    /// Pre-roll for the Gold Rush reward round — the round is bought with
    /// tickets before the clock starts: every TIME ticket buys 30 s, and you
    /// can stake as many as you hold.  (The ×2-coins boost is a separate
    /// in-round purchase, not part of the stake.)  With exactly 1 ticket the
    /// picker is skipped — Start stakes it for a straight 30 s round.  With
    /// none, the round can't begin (the Games hub also gates entry; this
    /// covers deep links and Play Again when broke).
    private var coinPitStakeOverlay: some View {
        let balance = gameState.tickets
        let cost    = CoinPayouts.goldRushTicketCost
        let blocks  = coinPitStakeTime              // 30-second blocks
        let total   = blocks * cost                 // tickets this stake spends
        let maxBlocks = max(1, balance / cost)

        return ZStack {
            Color.black.opacity(0.72).ignoresSafeArea()

            VStack(spacing: 18) {
                VStack(spacing: 6) {
                    Image(systemName: "ticket.fill")
                        .font(.system(size: 34, weight: .semibold))
                        .foregroundStyle(Color(red: 1.00, green: 0.82, blue: 0.28))
                    Text("Gold Rush")
                        .font(.system(size: 34, weight: .black, design: .rounded))
                        .foregroundStyle(.white)
                    Text(balance < cost
                         ? "\(balance) of \(cost) tickets"
                         : "You have \(balance) ticket\(balance == 1 ? "" : "s")")
                        .font(.system(size: 14, weight: .semibold, design: .rounded))
                        .foregroundStyle(Color(white: 0.65))
                        .monospacedDigit()
                }

                if balance < cost {
                    Text("A round costs \(cost) tickets. Win competitive games to earn them — 1 ticket per win.")
                        .font(.system(size: 14, weight: .medium, design: .rounded))
                        .foregroundStyle(Color(white: 0.6))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 12)
                } else if maxBlocks == 1 {
                    Text("\(cost) tickets buy 30 seconds of raining coins — everything you catch is yours. Double your coins mid-round for \(CoinPayouts.goldRushBoostTicketCost) tickets.")
                        .font(.system(size: 14, weight: .medium, design: .rounded))
                        .foregroundStyle(Color(white: 0.6))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 12)
                } else {
                    Text("Every \(cost) tickets buy 30 seconds. You can double your coins mid-round for \(CoinPayouts.goldRushBoostTicketCost) tickets.")
                        .font(.system(size: 13, weight: .medium, design: .rounded))
                        .foregroundStyle(Color(white: 0.55))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 12)

                    stakeRow("Time", "+30 s for \(cost) tickets",
                             value: $coinPitStakeTime,
                             lo: 1, hi: maxBlocks)

                    // What the stake buys, at a glance.
                    HStack(spacing: 14) {
                        Label("\(blocks * 30) s", systemImage: "clock.fill")
                        Label("\(total)/\(balance) tickets", systemImage: "ticket.fill")
                    }
                    .font(.system(size: 14, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(Color(red: 1.00, green: 0.82, blue: 0.28))
                }

                if balance >= cost {
                    Button { startCoinPitRound() } label: {
                        Text("Start — \(total) tickets")
                            .font(.system(size: 21, weight: .bold, design: .rounded))
                            .foregroundStyle(.black)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 15)
                            .background(
                                RoundedRectangle(cornerRadius: 18)
                                    .fill(Color(red: 1.00, green: 0.82, blue: 0.28))
                            )
                    }
                    .padding(.horizontal, 32)
                    .padding(.top, 4)
                }
            }
            .padding(.horizontal, 24)
        }
        .transition(.opacity)
        .onAppear { clampCoinPitStakes() }
    }

    /// One stake picker row — minus/plus around the current value, clamped
    /// to [lo, hi] (the bounds shrink as the other row eats the budget).
    private func stakeRow(_ title: String, _ detail: String,
                          value: Binding<Int>, lo: Int, hi: Int) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 16, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
                Text(detail)
                    .font(.system(size: 12, weight: .medium, design: .rounded))
                    .foregroundStyle(Color(white: 0.55))
            }
            Spacer()
            HStack(spacing: 14) {
                Button {
                    value.wrappedValue = max(lo, value.wrappedValue - 1)
                } label: {
                    Image(systemName: "minus.circle.fill")
                        .font(.system(size: 26))
                        .foregroundStyle(value.wrappedValue > lo ? Color.white : Color(white: 0.35))
                }
                .disabled(value.wrappedValue <= lo)

                Text("\(value.wrappedValue)")
                    .font(.system(size: 22, weight: .black, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.white)
                    .frame(minWidth: 30)

                Button {
                    value.wrappedValue = min(hi, value.wrappedValue + 1)
                } label: {
                    Image(systemName: "plus.circle.fill")
                        .font(.system(size: 26))
                        .foregroundStyle(value.wrappedValue < hi ? Color.white : Color(white: 0.35))
                }
                .disabled(value.wrappedValue >= hi)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(
            RoundedRectangle(cornerRadius: 16)
                .fill(Color(white: 0.13))
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title): \(value.wrappedValue). \(detail).")
    }

    /// Consume the staked tickets and arm the round.  The clock itself
    /// starts on the next physics tick (coinPitTick arms the deadline).
    private func startCoinPitRound() {
        clampCoinPitStakes()
        let time = max(1, coinPitStakeTime)                     // 30-second blocks
        let spent = time * CoinPayouts.goldRushTicketCost       // tickets
        guard gameState.spendTickets(spent) else { return }
        coinPitTimeTicketsStaked = time
        coinPitStakedMultiplier  = 1          // ×2 is an optional in-round buy
        coinPitStaked = true
        // S1-T7 `whimsy_high_roller`: tickets staked on this ONE round.  Fired
        // here with the time blocks (only after `spendTickets` commits — never
        // on a refund or an aborted stake), and again when the ×2 boost is
        // bought mid-round with blocks + boost, so the trophy sees the round's
        // whole stake.  It latches at 25 (see TrophyCatalog.json).
        gameState.recordCoinPitRoundStaked(tickets: spent)
        AnalyticsClient.shared.track(
            "goldrush_round_staked",
            properties: ["time_blocks": .int(time), "tickets": .int(spent)]
        )
    }

    /// Keep the pickers inside the live budget — the balance can shrink
    /// between rounds (Play Again after spending), so re-clamp on entry.
    private func clampCoinPitStakes() {
        // Blocks are limited only by what the balance can pay for.
        let affordable = gameState.tickets / CoinPayouts.goldRushTicketCost
        coinPitStakeTime = min(max(1, coinPitStakeTime), max(1, affordable))
    }

    /// Early-exit refund: leaving mid-round returns the tickets of every FULL
    /// 30 s block still un-played (boost tickets never refund).  No-op once
    /// the round finished, or before anything was staked.
    private func refundUnplayedCoinPitBlocks() {
        guard isCoinPit, coinPitStaked, !coinPitOver else { return }
        let unplayed: Int
        if let deadline = coinPitDeadline {
            let remaining = max(0, deadline.timeIntervalSinceNow)
            unplayed = Int(remaining / GameState.goldRushSecondsPerTicket)
        } else {
            // Staked but the clock never armed — nothing was played.
            unplayed = coinPitTimeTicketsStaked
        }
        coinPitStaked = false
        let refundBlocks = min(unplayed, coinPitTimeTicketsStaked)
        guard refundBlocks > 0 else { return }
        let refund = refundBlocks * CoinPayouts.goldRushTicketCost
        gameState.addTickets(refund)
        AnalyticsClient.shared.track(
            "goldrush_ticket_refund",
            properties: ["tickets": .int(refund)]
        )
    }

    // MARK: - Tutorial reward modal (one-time, after first L10 clear)
    //
    // Awarded after the tutorial — player picks ONE .standard-tier item
    // from ANY category to keep for free.  Selecting an item in any row
    // replaces any prior selection (across all categories).  The picked
    // item is granted + equipped on Claim.

    /// The starter sets offered after the tutorial: exactly Nature, Fire,
    /// Water and Storm, in that order (`CosmeticBundle.starterGiftIDs`).
    ///
    /// A later pick (after level 50, 100 or 200) offers the same list minus
    /// the collections the player already owns.  While that pick's reveal
    /// plays, the list is not on screen, so it changing as the gift lands
    /// is never seen.
    private var tutorialGiftBundles: [CosmeticBundle] {
        if pickMilestone != nil { return gameState.rewardCollectionsNotOwned }
        return CosmeticBundle.starterGift.filter { $0.isAvailable }
    }

    private var tutorialPickedBundle: CosmeticBundle? {
        guard let id = tutorialBundlePick else { return nil }
        return CosmeticBundle.catalogue.first { $0.id == id }
    }

    /// The set's element color, taken from its boundary (its most uniform
    /// piece), so each card reads as its theme at a glance.
    private func tutorialThemeColor(_ bundle: CosmeticBundle) -> Color {
        bundle.boundaries.first?.color ?? Color(white: 0.75)
    }

    /// The starter-set picker: a one-time, free choice.  A bottom-anchored
    /// card sized to its content (it scrolls only if it can't fit), over a
    /// dimmed game, with a short confetti burst when it appears.
    private var tutorialRewardOverlay: some View {
        ZStack(alignment: .bottom) {
            Color.black.opacity(0.80).ignoresSafeArea()

            if !reduceMotion, let start = tutorialConfettiStart {
                TutorialConfettiBurst(start: start)
                    .id(start)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
            }

            VStack(spacing: 0) {
                switch tutorialStage {
                case .choose:  tutorialChooseStep
                case .confirm: tutorialConfirmStep
                case .reveal:  tutorialRevealStep
                }
            }
            .padding(.top, 22)
            .padding(.bottom, 16)
            .frame(maxWidth: .infinity)
            .background(
                UnevenRoundedRectangle(topLeadingRadius: 28, topTrailingRadius: 28)
                    .fill(Color(white: 0.07))
                    .overlay(
                        UnevenRoundedRectangle(topLeadingRadius: 28, topTrailingRadius: 28)
                            .stroke(Color(white: 0.20), lineWidth: 1)
                    )
                    .ignoresSafeArea(edges: .bottom)
            )
            .animation(.easeInOut(duration: 0.25), value: tutorialStage)
        }
        .transition(.opacity)
        .onAppear {
            tutorialStage = .choose
            tutorialRevealCount = 0
            tutorialConfettiStart = Date()
            if gameState.hapticsEnabled { Haptics.success() }
        }
    }

    private var tutorialChooseStep: some View {
        VStack(spacing: 14) {
            VStack(spacing: 6) {
                Text(pickMilestone.map { "LEVEL \($0) COMPLETE" } ?? "TUTORIAL COMPLETE")
                    .font(.system(size: 12, weight: .heavy, design: .rounded))
                    .kerning(2)
                    .foregroundStyle(Color(red: 1.0, green: 0.82, blue: 0.35))
                Text(pickMilestone == nil ? "Choose your starter set" : "Choose a free collection")
                    .font(.system(size: 26, weight: .black, design: .rounded))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                Text("A one-time gift. Pick one — it's free, and it's yours to keep forever.")
                    .font(.system(size: 14, weight: .medium, design: .rounded))
                    .foregroundStyle(Color(white: 0.72))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 24)

            // Sized to its cards; scrolls only when the cards can't fit.
            ViewThatFits(in: .vertical) {
                tutorialCardList
                ScrollView { tutorialCardList }
                    .scrollBounceBehavior(.basedOnSize)
            }

            Button {
                guard tutorialBundlePick != nil else { return }
                if gameState.hapticsEnabled { Haptics.medium() }
                tutorialStage = .confirm
            } label: {
                Text(tutorialPickedBundle.map { "Choose \($0.displayName)" } ?? "Pick a set")
                    .font(.system(size: 18, weight: .bold, design: .rounded))
                    .foregroundStyle(tutorialBundlePick != nil ? Color.black : Color(white: 0.55))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 15)
                    .background(RoundedRectangle(cornerRadius: 18)
                        .fill(tutorialBundlePick != nil ? Color.white : Color(white: 0.20)))
            }
            .buttonStyle(.plain)
            .disabled(tutorialBundlePick == nil)
            .padding(.horizontal, 20)
        }
    }

    private var tutorialCardList: some View {
        VStack(spacing: 10) {
            ForEach(tutorialGiftBundles) { bundle in
                tutorialBundleCard(bundle, selected: tutorialBundlePick == bundle.id)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 2)
    }

    /// One starter-set card: the set's name with its element color, its six
    /// pieces, and — when selected — a live preview of the set on the board.
    private func tutorialBundleCard(_ bundle: CosmeticBundle, selected: Bool) -> some View {
        let theme: Color = tutorialThemeColor(bundle)
        return Button {
            if tutorialBundlePick != bundle.id {
                tutorialBundlePick = bundle.id
                tutorialPickPulse += 1
                if gameState.hapticsEnabled { Haptics.light() }
            }
        } label: {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Circle().fill(theme).frame(width: 12, height: 12)
                    Text(bundle.displayName)
                        .font(.system(size: 20, weight: .black, design: .rounded))
                        .foregroundStyle(.white)
                    Spacer()
                    if selected {
                        Image(systemName: "checkmark.seal.fill")
                            .font(.system(size: 22, weight: .bold))
                            .foregroundStyle(theme)
                    }
                }
                if selected {
                    // The one live preview: this set on the board.
                    LoadoutDiorama(loadout: Loadout(equippedIn: gameState).trying(bundle: bundle))
                        .environment(\.cosmeticMotion, .preview)
                        .frame(height: 104)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                }
                tutorialTileRow(bundle)
                if !selected {
                    Text(bundle.tagline)
                        .font(.system(size: 12, weight: .medium, design: .rounded))
                        .foregroundStyle(Color(white: 0.62))
                        .lineLimit(1)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 18)
                    .fill(LinearGradient(colors: [theme.opacity(selected ? 0.30 : 0.14),
                                                  Color(white: 0.10)],
                                         startPoint: .topLeading, endPoint: .bottomTrailing))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 18)
                    .stroke(selected ? theme : Color(white: 0.22), lineWidth: selected ? 2.5 : 1)
            )
            .shadow(color: selected ? theme.opacity(0.45) : .clear, radius: 12)
            .scaleEffect(selected && tutorialBouncing && !reduceMotion ? 1.04 : 1.0)
            .animation(.spring(response: 0.25, dampingFraction: 0.5), value: tutorialBouncing)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(bundle.displayName) starter set")
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .onChange(of: tutorialPickPulse) { _, _ in
            guard selected, !reduceMotion else { return }
            tutorialBouncing = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) { tutorialBouncing = false }
        }
    }

    /// The six pieces of a set as small frozen tiles, in slot order.
    private func tutorialTileRow(_ bundle: CosmeticBundle) -> some View {
        HStack(spacing: 6) {
            if let b = bundle.balls.first  { bundleSlotTile(b) }
            if let g = bundle.goals.first  { bundleSlotTile(g) }
            if let t = bundle.trails.first { bundleSlotTile(t) }
            if let f = bundle.floors.first { bundleSlotTile(f) }
            if let p = bundle.pits.first   { bundleSlotTile(p) }
            if let w = bundle.boundaries.first { bundleSlotTile(w) }
            Spacer(minLength: 0)
        }
        .environment(\.cosmeticMotion, .tileFrozen)
    }

    private var tutorialConfirmStep: some View {
        VStack(spacing: 16) {
            if let bundle = tutorialPickedBundle {
                Text("Choose \(bundle.displayName)?")
                    .font(.system(size: 26, weight: .black, design: .rounded))
                    .foregroundStyle(.white)
                Text("This is a one-time choice. The whole set is free and yours to keep forever.")
                    .font(.system(size: 14, weight: .medium, design: .rounded))
                    .foregroundStyle(Color(white: 0.72))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 24)
                tutorialTileRow(bundle)
                    .fixedSize()
                VStack(spacing: 6) {
                    Button { confirmTutorialBundle() } label: {
                        Text("Confirm")
                            .font(.system(size: 18, weight: .bold, design: .rounded))
                            .foregroundStyle(.black)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 15)
                            .background(RoundedRectangle(cornerRadius: 18)
                                .fill(tutorialThemeColor(bundle)))
                    }
                    .buttonStyle(.plain)
                    Button { tutorialStage = .choose } label: {
                        Text("Back")
                            .font(.system(size: 16, weight: .semibold, design: .rounded))
                            .foregroundStyle(Color(white: 0.75))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 20)
            }
        }
    }

    private var tutorialRevealStep: some View {
        VStack(spacing: 14) {
            if let bundle = tutorialPickedBundle {
                Image(systemName: "gift.fill")
                    .font(.system(size: 34, weight: .bold))
                    .foregroundStyle(tutorialThemeColor(bundle))
                Text("\(bundle.displayName) is yours!")
                    .font(.system(size: 28, weight: .black, design: .rounded))
                    .foregroundStyle(.white)
                Text("Equipped and ready to roll.")
                    .font(.system(size: 14, weight: .medium, design: .rounded))
                    .foregroundStyle(Color(white: 0.72))
                HStack(spacing: 6) {
                    revealTile(0, bundle.balls.first.map { AnyView(bundleSlotTile($0)) })
                    revealTile(1, bundle.goals.first.map { AnyView(bundleSlotTile($0)) })
                    revealTile(2, bundle.trails.first.map { AnyView(bundleSlotTile($0)) })
                    revealTile(3, bundle.floors.first.map { AnyView(bundleSlotTile($0)) })
                    revealTile(4, bundle.pits.first.map { AnyView(bundleSlotTile($0)) })
                    revealTile(5, bundle.boundaries.first.map { AnyView(bundleSlotTile($0)) })
                }
                .environment(\.cosmeticMotion, .tileFrozen)
                .padding(.bottom, 8)
            }
        }
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
        .onTapGesture { finishTutorialReward() }
    }

    /// One reveal tile: hidden until its turn, then pops in.
    @ViewBuilder
    private func revealTile(_ index: Int, _ tile: AnyView?) -> some View {
        if let tile {
            let shown: Bool = index < tutorialRevealCount
            tile
                .opacity(shown ? 1 : 0)
                .scaleEffect(shown || reduceMotion ? 1 : 0.6)
        }
    }

    /// A 40×40 preview tile for one of a bundle's cosmetics (reuses rewardPreview).
    @ViewBuilder
    private func bundleSlotTile<Item: CosmeticItem>(_ item: Item) -> some View {
        rewardPreview(for: item)
            .frame(width: 40, height: 40)
            .background(RoundedRectangle(cornerRadius: 9).fill(Color(white: 0.13)))
    }

    /// Compact previews mirror the shop's category-specific renderings.
    @ViewBuilder
    private func rewardPreview<Item: CosmeticItem>(for item: Item) -> some View {
        switch item {
        case let s as BallSkin:
            BallSkinView(skin: s, diameter: 48)
                .padding(6)
        case let g as GoalSkin:
            // The real goal, drawn by the game's own renderer, with Shop-tile
            // motion: gentle 15 fps while visible, frozen on its hero frame
            // under Reduce Motion, held while the list scrolls.
            GoalSkinView(goal: g)
                // Faint light rim so dark goals stay visible on the dark
                // card.  Reward pictures only — never the in-game goal.
                .overlay(Circle().strokeBorder(Color.white.opacity(0.30), lineWidth: 1))
                .padding(6)
                .cosmeticTileMotion(heroTime: CosmeticTileHero.goal(g))
        case let t as TrailColor:
            Canvas { ctx, size in
                var path = Path()
                let n = 10
                for i in 0..<n {
                    let p = Double(i) / Double(n - 1)
                    let x = size.width  * CGFloat(0.15 + p * 0.7)
                    let y = size.height * CGFloat(0.85 - p * 0.7)
                    if i == 0 { path.move(to: CGPoint(x: x, y: y)) }
                    else      { path.addLine(to: CGPoint(x: x, y: y)) }
                }
                ctx.stroke(path,
                           with: .color(t == .rainbow
                                        ? Color(red: 0.95, green: 0.30, blue: 0.85)
                                        : t.color),
                           style: StrokeStyle(lineWidth: 4, lineCap: .round))
            }
            .padding(4)
        case let f as Floor:
            ZStack {
                RoundedRectangle(cornerRadius: 7).fill(f.color)
            }
            .padding(4)
        case let p as Pit:
            ZStack {
                RoundedRectangle(cornerRadius: 7).fill(Color(white: 0.20))
                RoundedRectangle(cornerRadius: 2).fill(p.color).frame(width: 22, height: 12)
            }
            .padding(4)
        case let w as Boundary:
            RoundedRectangle(cornerRadius: 7)
                .strokeBorder(LinearGradient(colors: [w.edgeColor, w.color, w.deepColor],
                                             startPoint: .top, endPoint: .bottom),
                              lineWidth: 5)
                .padding(5)
        case _ as MusicTrack:
            Image(systemName: "music.note")
                .font(.system(size: 22, weight: .semibold))
                .foregroundStyle(
                    LinearGradient(
                        colors: [Color(red: 0.45, green: 0.65, blue: 1.0),
                                 Color(red: 0.25, green: 0.40, blue: 0.85)],
                        startPoint: .top, endPoint: .bottom
                    )
                )
        default:
            EmptyView()
        }
    }

    // MARK: - Welcome moment (one-time, after first L1 clear)

    private var welcomeMomentOverlay: some View {
        ZStack {
            Color.black.opacity(0.88).ignoresSafeArea()

            // Continuous sparkle burst behind the text
            TimelineView(.animation) { tl in
                Canvas { ctx, size in
                    drawWelcomeSparkles(ctx: ctx, size: size,
                                        t: tl.date.timeIntervalSinceReferenceDate)
                }
            }
            .ignoresSafeArea()
            .allowsHitTesting(false)

            VStack(spacing: 16) {
                Spacer()

                Text("Roll Along friend!")
                    .font(.system(size: 46, weight: .black, design: .rounded))
                    .foregroundStyle(
                        LinearGradient(
                            colors: [.white, Color(white: 0.82)],
                            startPoint: .top, endPoint: .bottom
                        )
                    )
                    .shadow(color: .black.opacity(0.55), radius: 14, y: 6)
                    .multilineTextAlignment(.center)

                Text("Welcome to your journey.\nReady for level 2?")
                    .font(.system(size: 17, weight: .medium, design: .rounded))
                    .foregroundStyle(Color(white: 0.80))
                    .multilineTextAlignment(.center)
                    .lineSpacing(4)
                    .padding(.top, 4)

                Spacer()

                Button {
                    dismissWelcomeMoment()
                } label: {
                    Text("Let's go")
                        .font(.system(size: 19, weight: .bold, design: .rounded))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 56)
                        .padding(.vertical, 14)
                        .background(
                            RoundedRectangle(cornerRadius: 18)
                                .fill(Color.white)
                        )
                }
                .padding(.bottom, 80)
            }
            .padding(.horizontal, 32)
        }
        .contentShape(Rectangle())
        .onTapGesture { dismissWelcomeMoment() }
        .transition(.opacity)
    }

    /// Rainbow particle burst — drifting + twinkling, full-screen.
    /// Shares the visual language of the rainbow goal and AI play button.
    private func drawWelcomeSparkles(ctx: GraphicsContext, size: CGSize, t: Double) {
        let cx = size.width / 2
        let cy = size.height / 2
        let count = 56

        for i in 0..<count {
            let seed  = Double(i)
            let phase = seed / Double(count)

            // Position: drift around centre with two overlaid orbits
            let angle  = phase * 2 * .pi + seed * 1.3
            let radius = size.width * (0.15 + 0.55 * (0.5 + 0.5 * sin(t * 0.32 + seed * 1.7)))
            let px = cx + cos(angle + t * 0.10) * radius
            let py = cy + sin(angle + t * 0.10) * radius
            let pCtr = CGPoint(x: px, y: py)

            // Twinkle pulse
            let twinkFreq = 2.4 + (seed.truncatingRemainder(dividingBy: 7)) * 0.55
            let raw       = (sin(t * twinkFreq + phase * .pi * 4) + 1) / 2
            let twinkle   = pow(raw, 2.2)

            let hue   = (phase + t * 0.075).truncatingRemainder(dividingBy: 1.0)
            let alpha = 0.30 + twinkle * 0.70
            let pR    = CGFloat(2.5 + twinkle * 7.0)
            let color = Color(hue: hue, saturation: 1.0, brightness: 0.65 + twinkle * 0.35)

            // Glow
            let gR = pR * 4.0
            ctx.fill(
                Path(ellipseIn: CGRect(x: px-gR, y: py-gR, width: gR*2, height: gR*2)),
                with: .radialGradient(
                    Gradient(colors: [color.opacity(alpha * 0.40), .clear]),
                    center: pCtr, startRadius: 0, endRadius: gR
                )
            )

            // Core
            ctx.fill(
                Path(ellipseIn: CGRect(x: px-pR, y: py-pR, width: pR*2, height: pR*2)),
                with: .radialGradient(
                    Gradient(stops: [
                        .init(color: Color.white.opacity(alpha),       location: 0.00),
                        .init(color: color.opacity(alpha),             location: 0.45),
                        .init(color: color.opacity(alpha * 0.15),      location: 1.00),
                    ]),
                    center: pCtr, startRadius: 0, endRadius: pR
                )
            )

            // Sparkle cross at peak brightness
            if twinkle > 0.62 {
                let intensity = CGFloat((twinkle - 0.62) / 0.38)
                let arm  = pR * 2.4 * intensity
                let stem = CGFloat(0.9)
                ctx.fill(Path(CGRect(x: px-arm,    y: py-stem/2, width: arm*2, height: stem)),
                         with: .color(Color.white.opacity(Double(intensity) * 0.90)))
                ctx.fill(Path(CGRect(x: px-stem/2, y: py-arm,    width: stem,  height: arm*2)),
                         with: .color(Color.white.opacity(Double(intensity) * 0.90)))
            }
        }
    }

    /// Tapped from the "Next Level" button on the win overlay.
    /// "Next Level" handler from the win overlay.  Routes through one-time
    /// moments (welcome after L1, tutorial reward after L10) when applicable;
    /// otherwise just advances + respawns.
    private func advanceFromLevelClear() {
        // Challenge of the Day — advance through its 1-3 levels; on the last,
        // bank the reward, mark today done, and pop home.
        if case .oneShot = activeMode.progression {
            if gameState.advanceDailyChallenge() {
                gameState.completeTodaysDailyChallenge()
                AnalyticsClient.shared.track("daily_challenge_completed")
                nav.goHome()
            } else {
                spawnBall(in: arenaSize)
            }
            return
        }
        // Challenge tracks bypass the climb's welcome/tutorial moments.
        if case .challengeTrack = activeMode.progression {
            let completed = gameState.advanceTrackLevel()
            if completed {
                // Level 100 cleared — pop back to the track select screen.
                nav.goHome()
            } else {
                spawnBall(in: arenaSize)
            }
            return
        }
        if gameState.currentLevel == 1 && !gameState.seenWelcomeMoment {
            withAnimation(.easeInOut(duration: 0.32)) { showWelcomeMoment = true }
        } else if gameState.currentLevel == 10 && !gameState.seenTutorialReward {
            pickMilestone = nil
            withAnimation(.easeInOut(duration: 0.32)) { showTutorialReward = true }
        } else if let milestone = gameState.collectionPickDue {
            // A free collection pick is owed (the player has passed level
            // 50, 100 or 200 and has not taken that pick).
            if gameState.rewardCollectionsNotOwned.isEmpty {
                // Nothing left on the list to give: close it and move on.
                gameState.closeCollectionPick(milestone)
                continueAfterLevelClear()
            } else {
                pickMilestone = milestone
                tutorialBundlePick = nil
                withAnimation(.easeInOut(duration: 0.32)) { showTutorialReward = true }
            }
        } else {
            continueAfterLevelClear()
        }
    }

    /// On to the next level, or back to the level selector when the level
    /// just cleared is the last one in the pack.
    private func continueAfterLevelClear() {
        if gameState.isOnLastLevel {
            // Every level passed: the end room, from Home, when it is due
            // (Home shows it as soon as it is front-most).  Otherwise back to
            // the level selector.
            if gameState.endRoomDue != nil { nav.goHome() } else { nav.goToLevels() }
        } else {
            gameState.advanceLevel()
            spawnBall(in: arenaSize)
        }
    }

    private func dismissWelcomeMoment() {
        gameState.seenWelcomeMoment = true
        AnalyticsClient.shared.track("welcome_moment_dismissed")
        gameState.advanceLevel()
        spawnBall(in: arenaSize)
        withAnimation(.easeInOut(duration: 0.32)) {
            showWelcomeMoment = false
        }
    }

    /// Confirm handler for the starter-set picker.  Grants the whole set as a
    /// free gift (Sell Back keeps it, never refunds it), equips it, records
    /// the pick for the Welcome Gift timing, then plays the short reveal.
    private func confirmTutorialBundle() {
        guard let bundle = tutorialPickedBundle else { return }

        // Gift the whole collection, put it on, and send the pick event
        // (level 10 for the tutorial reward, else the milestone).
        gameState.takeRewardCollection(bundle, pickLevel: pickMilestone ?? 10)
        if pickMilestone == nil {
            gameState.seenTutorialReward = true
            // The Welcome Gift waits for a later app open than this one.
            gameState.markTutorialPickedThisOpen()
            AnalyticsClient.shared.track(
                "tutorial_bundle_claimed",
                properties: ["bundle": .string(bundle.id)]
            )
        }
        if gameState.hapticsEnabled { Haptics.success() }

        tutorialRevealCount = reduceMotion ? 6 : 0
        tutorialStage = .reveal
        tutorialConfettiStart = Date()
        let animate = !reduceMotion
        Task { @MainActor in
            if animate {
                for n in 1...6 {
                    try? await Task.sleep(nanoseconds: 140_000_000)
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.6)) {
                        tutorialRevealCount = n
                    }
                }
            }
            try? await Task.sleep(nanoseconds: 1_100_000_000)
            finishTutorialReward()
        }
    }

    /// Closes the picker after the reveal and continues to level 11.  Safe to
    /// call twice (a tap on the reveal and the timer): only the first acts.
    private func finishTutorialReward() {
        guard showTutorialReward, tutorialStage == .reveal else { return }
        withAnimation(.easeInOut(duration: 0.32)) { showTutorialReward = false }
        tutorialStage = .choose
        tutorialConfettiStart = nil
        pickMilestone = nil
        continueAfterLevelClear()
    }

    // MARK: - Game logic

    private func spawnBall(in size: CGSize) {
        // Lives gate — non-tutorial levels require a life to attempt.
        // If the player tries to spawn with zero lives, show the
        // out-of-lives overlay instead.
        if activeMode.lives == .consume,
           !gameState.isTutorialLevel(gameState.currentLevel),
           !gameState.unlimitedLives,
           gameState.totalLives <= 0 {
            withAnimation(.easeInOut(duration: 0.28)) { showOutOfLives = true }
            return
        }
        showOutOfLives = false

        // Clear any in-flight pit-fall state from a prior attempt so the
        // fresh ball spawns at full size/opacity and physics runs immediately.
        endPitFallStateWithoutAnimation()
        pitLandingEvent = nil

        // If a ball Pack is equipped, advance to its next shuffled skin so
        // every attempt rolls a different member of the pack.
        gameState.advancePackSkin()

        ball = Ball(position: startPoint(in: size), velocity: .zero)
        goalBurst = nil  // clear any leftover burst from previous level
        coinsPickedThisAttempt = []
        routeLog.recorder.reset()   // a new run, a new route
        trailMarks.clear()
        // Coin Pit: a fresh ball means a fresh round — clear the rain, the
        // clock, and the stake (the stake overlay re-appears for the next
        // round; defaults reset to the minimum 1-time-ticket buy).
        if isCoinPit {
            fallingCoins.removeAll()
            coinPitDeadline    = nil
            coinPitLastRelease = nil
            coinPitReleased    = 0
            coinPitScore       = 0
            coinPitOver        = false
            coinPitStaked            = false
            coinPitTimeTicketsStaked = 0
            coinPitStakedMultiplier  = 1
            coinPitStakeTime         = 1
        }
        // Engage the spawn lock — physics is paused, border shows the
        // "armed" white state, and a "Tap to start" hint sits above the
        // ball.  levelStartTime is intentionally NOT set here — it's set
        // when the lock releases (via tap or 1.5s timeout) so star-time
        // scoring measures real play, not the prep window.
        levelStartTime = nil
        // L1 phased tutorial — runs WHENEVER the player has L1 as
        // their only unlocked level AND hasn't passed it yet (no
        // recorded best time).  This covers:
        //   • Fresh installs (highestUnlocked = 1, time = nil)
        //   • "Reset level progress" from Settings (same state)
        //   • Mid-tutorial bails that came back later
        //
        // Once L1 is cleared (bestTime[1] gets set), every subsequent
        // spawn — Replay, Next Level → ... → L1 from Level Select —
        // uses the standard 1.5s spawn-lock with the normal hint.
        //
        // Any banked coin progress on L1 from a prior aborted tutorial
        // is wiped so the Phase 2 pickup flow works fresh.
        // The phased L1 tutorial belongs to the climb only — never run it in
        // an alternate mode (e.g. a new player who taps Zen Garden before
        // clearing L1 would otherwise get climb intro hints in the sandbox).
        var isClimb: Bool { if case .mainClimb = activeMode.progression { return true } else { return false } }
        let isFirstL1Run = isClimb
                        && gameState.currentLevel == 1
                        && gameState.time(for: 1) == nil
        if isFirstL1Run {
            tutorialPhase  = .introHint
            spawnLockUntil = .distantFuture
            gameState.clearCollectedCoins(for: 1)
            tutorialCoinBonus = 0
        } else {
            tutorialPhase  = .notTutorial
            // Zen Garden has no "tap to start" — the ball rests, locked, until
            // the player holds the garden to roll it (see tick()).
            spawnLockUntil = usesSandTrail ? nil : newSpawnLock
            tutorialCoinBonus = 0
        }

        // Preview recorder: an armed recorder (debug builds only) captures
        // the next Adventure level, never the L1 tutorial or another mode.
        if isClimb && !isFirstL1Run {
            ReplayRecorder.shared.beginIfArmed(layout: effectiveLayout, arena: size,
                                               ballRadius: ballRadius,
                                               coinRadius: coinRadius,
                                               level: gameState.currentLevel)
        } else {
            ReplayRecorder.shared.cancelRun()
        }

        // S1-T7 `skill_first_try` arming.  A run is a clean first attempt only
        // when spawning a climb level the player has NEVER cleared, for the
        // FIRST time this session: `firstAttemptArmedLevel != level` gates out
        // the Replay/respawn re-spawn (same level spawned again → disarm).  A
        // fall clears the flag directly (`fireFell`).  The trophy decision is
        // GameState's; this only carries the run fact.
        let clearLevel = gameState.currentLevel
        if isClimb,
           gameState.time(for: clearLevel) == nil,
           firstAttemptArmedLevel != clearLevel {
            firstAttemptArmedLevel = clearLevel
            firstAttemptClean = true
        } else {
            firstAttemptClean = false
        }
        withAnimation(.easeOut(duration: 0.2)) { phase = .playing }

        // S2-T2: a tilt run is now live — arm the trophy-toast queue so any
        // unlock earned during this run is HELD and coalesced, never shown
        // mid-run (design.md §6).  Each terminal result overlay drains it via
        // `endTrophyRun()` on appearance.  Idempotent across Replay/respawn.
        gameState.beginTrophyRun()

        // `level_attempt` is a climb-funnel event keyed to a climb level —
        // only meaningful for goal-reaching modes (the climb today, themed
        // challenge tracks later).  Endless/score modes like Zen Garden have
        // no "level attempt," so logging one against the player's current
        // climb level would pollute the climb's attempt→complete funnel.
        if activeMode.goal == .reachGoal {
            AnalyticsClient.shared.track(
                "level_attempt",
                properties: [
                    "game_mode":   .string(activeMode.id),
                    "tier":        .string(layout.tier.rawValue),
                    "is_tutorial": .bool(gameState.isTutorialLevel(gameState.currentLevel)),
                ],
                level: gameState.currentLevel
            )
        }
        // Challenge Track funnel: parallel start event so we can measure
        // started → cleared drop-off per track and level.
        if case .challengeTrack(let trackID) = activeMode.progression {
            AnalyticsClient.shared.track(
                "track_level_started",
                properties: [
                    "track_id": .string(trackID),
                    "level":    .int(gameState.activeTrackLevel),
                ]
            )
        }
    }

    private func tick(geoSize: CGSize) {
        // `isSinkingIntoPit` freezes physics while the ball plays its
        // fall-into-the-pit animation — without this the ball would keep
        // rolling (and re-triggering the fall) behind the end screen.
        guard phase == .playing, !isSinkingIntoPit, !showDailyQuitConfirm, var b = ball else { return }

        // Spawn-lock: physics is paused while the player gets oriented.
        // When the lock expires naturally we arm levelStartTime here (so
        // star-time scoring starts the moment the player could actually
        // input).  Tap-to-start handles the early-release path.
        if let until = spawnLockUntil {
            if Date.now < until { return }
            spawnLockUntil = nil
            levelStartTime = .now
        }

        // Coin Pit: once the round ends, freeze play behind the payout card.
        if isCoinPit && coinPitOver { return }

        let dt = CGFloat(tickRate)

        // Zen Garden control:
        //   • an auto-pattern drives the ball along its parametric path, or
        //   • the ball is locked in place unless the player is holding the
        //     garden (manual roll falls through to the normal tilt physics).
        if usesSandTrail {
            if let pattern = zenPattern {
                // Map the 0…1 speed fraction to loops-per-second.  One loop is
                // the full multi-pass fill (a long path), so the rate is small —
                // the ball's visible pace stays calm (very slow → brisk).
                let rate = 0.008 + 0.04 * zenSpeedFraction
                zenPatternPhase += rate * Double(dt)
                let p = pattern.point(progress: zenPatternPhase, in: geoSize)
                b.position = p
                b.velocity = .zero
                ball = b
                addSandPoint(p, size: geoSize)
                return
            }
            if !zenTouching {
                b.velocity = .zero
                ball = b
                return
            }
        }

        // Reduce Motion: dampen tilt acceleration so the ball is easier to
        // control for players sensitive to fast motion.
        let accelScale: CGFloat = reduceMotion ? 1080 : 1800
        b.velocity.dx += CGFloat(motion.gravity.x) * accelScale * dt
        b.velocity.dy += CGFloat(motion.gravity.y) * accelScale * dt

        b.velocity.dx *= 0.985
        b.velocity.dy *= 0.985

        if motion.gravity == .zero && hypot(b.velocity.dx, b.velocity.dy) < 6 {
            b.velocity = .zero
        }

        b.position.x += b.velocity.dx * dt
        b.position.y += b.velocity.dy * dt

        // Zen Garden manual roll bakes into the persistent sand image (same as
        // the auto-pattern), so a hand-raked garden also fills and stays.
        if usesSandTrail {
            addSandPoint(b.position, size: geoSize)
        }
        // Cosmetic trail — lay marks where the ball has been (fixed spacing,
        // each mark fading on its own clock; see `TrailMarks`).  Called every
        // tick, moving or not, so old marks expire while the ball rests.
        else if gameState.equippedTrail != .none {
            trailMarks.add(b.position, at: Date().timeIntervalSinceReferenceDate,
                           lifetime: trailLifetime, cap: trailCap)
        } else if !trailMarks.isEmpty {
            trailMarks.clear()
        }

        // Screen-edge wall bounces.  The screen border is a permanent
        // boundary on every level — the ball always bounces off it.
        // (Death zones come from explicit hole-rects in the level
        // layout, NOT from rolling off the edge of the screen.  Easy
        // levels strip the standard side-wall holes, so without these
        // bounces the ball would tumble straight off into the
        // off-screen fall detector.)
        //
        // Bounce coefficient 0.55 matches the original top/bottom feel.
        // Squash + haptic only fire above the velocity threshold so a
        // ball that's barely resting against the wall doesn't pulse
        // continuously.
        let r = effectiveBallRadius
        let bounceVelocityThreshold: CGFloat = 180  // below this, no feedback
        if b.position.y < r {
            b.position.y = r
            let incoming = abs(b.velocity.dy)
            b.velocity.dy = -b.velocity.dy * 0.55
            if incoming > bounceVelocityThreshold { fireWallHit(axis: .vertical, force: incoming) }
        }
        if b.position.y > geoSize.height - r {
            b.position.y = geoSize.height - r
            let incoming = abs(b.velocity.dy)
            b.velocity.dy = -b.velocity.dy * 0.55
            if incoming > bounceVelocityThreshold { fireWallHit(axis: .vertical, force: incoming) }
        }
        if b.position.x < r {
            b.position.x = r
            let incoming = abs(b.velocity.dx)
            b.velocity.dx = -b.velocity.dx * 0.55
            if incoming > bounceVelocityThreshold { fireWallHit(axis: .horizontal, force: incoming) }
        }
        if b.position.x > geoSize.width - r {
            b.position.x = geoSize.width - r
            let incoming = abs(b.velocity.dx)
            b.velocity.dx = -b.velocity.dx * 0.55
            if incoming > bounceVelocityThreshold { fireWallHit(axis: .horizontal, force: incoming) }
        }

        // Coin Pit: rain, fall, and catch the falling coins for this round.
        if isCoinPit { coinPitTick(ballPos: b.position, size: geoSize, dt: dt) }

        // Preview recorder (debug builds only; a no-op unless a recording
        // is running — see ReplayRecorder in LoadoutDiorama.swift).
        ReplayRecorder.shared.frame(b.position)

        // Coin pickup — collect any not yet picked this attempt + not banked.
        // Multiple coins can be collected per run.  Driven by
        // effectiveLayout so the L1 tutorial doesn't allow pickups while
        // coins aren't yet "revealed".
        let banked = bankedCoinIndices
        for (idx, c) in effectiveLayout.coins.enumerated() {
            if coinsPickedThisAttempt.contains(idx) { continue }
            if banked.contains(idx) { continue }
            let cx = c.x * geoSize.width
            let cy = c.y * geoSize.height
            let dist = hypot(b.position.x - cx, b.position.y - cy)
            if dist < effectiveBallRadius + coinRadius {
                coinsPickedThisAttempt.insert(idx)
                ReplayRecorder.shared.coin(idx)
                fireCoinPickup()
            }
        }

        // L1 tutorial — 3rd coin pickup advances to the hole-intro hint.
        // Banking + reward happens here (instead of at level clear) so a
        // fall in the subsequent .playing phase doesn't make the coins
        // re-appear as pickable on respawn.
        //
        // `coinsPickedThisAttempt` is INTENTIONALLY left populated for
        // the rest of this attempt — that's what keeps the coin layer
        // from re-rendering the now-banked coins as dimmed "ghosts" the
        // instant they're banked.  handleLevelClear filters
        // already-banked indices out of its reward math so the player
        // isn't paid twice.
        if tutorialPhase == .collectingCoins,
           coinsPickedThisAttempt.count >= effectiveLayout.coins.count,
           !effectiveLayout.coins.isEmpty {
            let picked = coinsPickedThisAttempt
            let bonus  = picked.count * GameState.coinPerPickup
            gameState.bankCoins(for: gameState.currentLevel, indices: picked)
            gameState.addCoins(bonus)
            tutorialCoinBonus += bonus    // surface this in lastClearedCoinReward
            enterShowHoleHint()
            ball = b   // commit ball position to state before bailing
            return     // skip goal/hole checks this tick — physics locks anyway
        }

        // Goal check.  The target is always rendered (so the player
        // sees the destination even during the tutorial), but it's
        // only WIN-eligible once the player has met the hole — i.e.
        // tutorial is either over (`.playing`) or never started
        // (`.notTutorial`).  This stops a first-time L1 player from
        // accidentally rolling into the goal during the free-roam or
        // coin-collecting phases and skipping the rest of the tour.
        // The goal is only a winning target in modes that win by reaching it.
        // ClimbMode's goal is `.reachGoal`, so this is unchanged today;
        // endless/score modes (Zen, Snake, Coin Pit) never trigger a win here.
        let goalLive = activeMode.goal == .reachGoal
            && (tutorialPhase == .playing || tutorialPhase == .notTutorial)
        // Adventure only: note where the marble is, a few times a second.
        if recordsRoute {
            let at = PlayfieldPoint.fractions(of: b.position, in: geoSize)
            routeLog.recorder.tick(x: at.x, y: at.y, dt: tickRate)
        }
        let gp = goalPoint(in: geoSize)
        if goalLive,
           hypot(b.position.x - gp.x, b.position.y - gp.y) < effectiveBallRadius * 1.7 {
            ball = b
            ReplayRecorder.shared.finish(.goal)
            handleLevelClear(at: gp)
            return
        }

        // Hole check
        if isInHole(position: b.position, size: geoSize) || b.position.x < -r || b.position.x > geoSize.width + r {
            // No-fail modes (Zen Garden) can't lose: there's nothing to fall
            // into and no Oops state.  If the ball somehow escapes a wall
            // bounce under extreme velocity, quietly recenter and carry on —
            // no life, no overlay, no analytics fail event.
            if activeMode.onFail == FailKind.none {
                ball = Ball(position: startPoint(in: geoSize), velocity: .zero)
                return
            }
            // Spawn-grace: a fall registered in the first ~300ms of an
            // attempt is almost always spurious — the player hasn't had
            // time to tilt yet, motion gravity is still ramping, or the
            // freshly-spawned ball briefly overlaps a hole rect during
            // the respawn animation.  Without this guard, tapping Replay
            // right after a fast clear can register a "fall" before the
            // player even sees the ball, silently consuming a life and
            // jumping straight to Out of Lives.
            //
            // Per design: a life is consumed only when the ball falls
            // *during gameplay the player actually had time to play*.
            let elapsedSinceSpawn = levelStartTime.map { Date.now.timeIntervalSince($0) } ?? 0
            if elapsedSinceSpawn < 0.3 {
                // Reset to start with zero velocity — gives the player a
                // clean re-attempt without burning a life.  The next
                // tick will run with a fresh velocity vector.
                ball = Ball(position: startPoint(in: geoSize), velocity: .zero)
                return
            }

            ball = b
            // Where the marble fell, as fractions of the playfield: the same
            // units the level pack uses, so falls can be laid over a level.
            let fell = PlayfieldPoint.fractions(of: b.position, in: geoSize)
            var failProperties: [String: AnyEncodable] = [
                "tier":          .string(layout.tier.rawValue),
                "time_to_fail":  .double(elapsedSinceSpawn),
                "coins_picked":  .int(coinsPickedThisAttempt.count),
                "is_tutorial":   .bool(gameState.isTutorialLevel(gameState.currentLevel)),
                "game_mode":     .string(activeMode.id),
                "fall_x":        .double(fell.x),
                "fall_y":        .double(fell.y),
            ]
            for (key, value) in finishedRoute(endingAt: fell) { failProperties[key] = value }
            AnalyticsClient.shared.track(
                "level_fail",
                properties: failProperties,
                level: gameState.currentLevel
            )
            // Hand off to the pit-fall animation: freeze physics, fire the
            // loss feedback once, sink the ball into the depth, then resolve
            // to the right end state.  The branching that used to live here
            // (tutorial reset / Out-of-Lives / Oops / CotD attempts) now runs
            // in `resolvePitFall`, after the ball has visibly fallen away.
            ReplayRecorder.shared.finish(.pit)
            beginPitFall(at: b.position, geoSize: geoSize)
            return
        }

        ball = b
    }

    // MARK: - Pit-fall sequence

    /// Begins the "ball sinks into the pit" animation.  Fires the single
    /// loss feedback (one haptic double-tap + one screen shake + life
    /// consumption, all via `fireFell`), kicks off a pit-specific landing
    /// reaction, animates the ball dropping out of view, and schedules
    /// `resolvePitFall` to surface the end screen once it has vanished.
    private func beginPitFall(at point: CGPoint, geoSize: CGSize) {
        // Re-entrancy guard — a single fall must not stack feedback or
        // schedule multiple resolutions.
        guard !isSinkingIntoPit else { return }
        isSinkingIntoPit = true

        // The one-and-only loss feedback for this fall.
        fireFell()

        // Pit-specific splash / ember / smoke reaction at the entry point.
        // Suppressed under Reduce Motion (the ball still sinks, just plainly).
        if !reduceMotion {
            pitLandingEvent = PitLandingEvent(center: point, start: .now, pit: pit)
        }

        // Animate the descent.  Reduce Motion skips the long drop and just
        // resolves promptly so motion-sensitive players aren't held on a
        // moving ball.
        // A/B test (1.1): the sink length may be the one setting under test.
        // Asked only when the sink is shown, so a player with Reduce Motion
        // on (who sees no sink) is never counted as having seen a variant.
        let duration = reduceMotion ? 0.0 : ABTestStore.shared.value(.pitFallSeconds, default: pitFallDuration)
        if duration > 0 {
            withAnimation(.easeIn(duration: duration)) { pitSunk = true }
        } else {
            pitSunk = true
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + duration + 0.02) {
            resolvePitFall(geoSize: geoSize)
        }
    }

    /// Runs once the ball has sunk out of view: clears the sink state and
    /// surfaces the correct end screen (tutorial reset / Out-of-Lives /
    /// Oops).  Guarded so a mid-fall navigation away (e.g. tapping Home)
    /// can't fire a stale resolution.
    private func resolvePitFall(geoSize: CGSize) {
        guard isSinkingIntoPit else { return }

        // L1 first-time-play tutorial: a fall during the tour just drops the
        // player out of the phased tutorial and respawns at the start — no
        // Oops, no life lost (L1 is a tutorial level so `consumeLife` was a
        // no-op above).  Banked coins reappear as dimmed indicators.
        if gameState.currentLevel == 1 && tutorialPhase != .notTutorial {
            tutorialPhase = .notTutorial
            coinsPickedThisAttempt = []
            // The mid-tour coin credit was already paid AND its coins are now
            // banked (un-pickable on the respawn), so leaving the bonus set
            // would subtract it from the eventual clear's payout — zero it so
            // the clear pays its full tier bonus.
            tutorialCoinBonus = 0
            levelStartTime = nil
            spawnLockUntil = newSpawnLock
            respawnAfterPitFall(in: geoSize)
            return
        }

        // Clear the sink flags WITHOUT animation so the (now-hidden) ball
        // doesn't visibly "rise" back out before the overlay covers it.
        endPitFallStateWithoutAnimation()
        // The ball has fallen away — drop it so nothing renders or jitters
        // behind the end card.  Replay/Next re-creates it via `spawnBall`.
        ball = nil

        // Challenge of the Day: no real lives are ever spent.  Each sub-level
        // grants a fixed number of free attempts — spend one here; if it was
        // the last, the day is failed (no reward, greyed in the hub) with a
        // "Better Luck Tomorrow" send-off, otherwise it's a normal Oops retry
        // (which shows the attempts that remain).
        if isDaily {
            if gameState.recordDailyAttemptFailure() {
                gameState.failTodaysDailyChallenge()
                AnalyticsClient.shared.track(
                    "daily_challenge_failed",
                    properties: ["sub_level": .int(gameState.dailyChallengeIndex)]
                )
                phase = .fell
                withAnimation(.easeInOut(duration: 0.28)) { showDailyFailed = true }
            } else {
                withAnimation(.easeIn(duration: 0.22)) { phase = .fell }
            }
            return
        }

        // If that was the player's last life, go straight to Out of Lives;
        // otherwise show the Oops screen.  Tutorial levels (lives not
        // consumed) keep totalLives > 0 and always take the Oops path.
        // Only modes that spend lives can run out — a free mode (Zen Garden,
        // the Gold Rush coin pit) must never show Out of Lives.
        if activeMode.lives == .consume,
           !gameState.isTutorialLevel(gameState.currentLevel),
           !gameState.unlimitedLives,
           gameState.totalLives <= 0 {
            withAnimation(.easeInOut(duration: 0.28)) { showOutOfLives = true }
        } else {
            withAnimation(.easeIn(duration: 0.22)) { phase = .fell }
        }
    }

    /// Respawns the ball at the start after a tutorial-L1 pit fall, resetting
    /// the sink state without an unwanted reverse animation.
    private func respawnAfterPitFall(in geoSize: CGSize) {
        endPitFallStateWithoutAnimation()
        ball = Ball(position: startPoint(in: geoSize), velocity: .zero)
    }

    /// Resets the pit-fall flags outside any animation transaction, so the
    /// next ball appears at full size/opacity instantly rather than easing
    /// up out of the depth.
    private func endPitFallStateWithoutAnimation() {
        var txn = Transaction()
        txn.disablesAnimations = true
        withTransaction(txn) {
            isSinkingIntoPit = false
            pitSunk = false
        }
    }

    // MARK: - Feedback fan-out

    private enum BounceAxis { case horizontal, vertical }

    private func fireWallHit(axis: BounceAxis, force: CGFloat) {
        if gameState.hapticsEnabled { Haptics.light() }
        AudioManager.shared.playBounce(enabled: gameState.soundEnabled)
        // Skip squash animation under Reduce Motion — scale changes can feel
        // jarring for motion-sensitive users.
        if !reduceMotion { squashTrigger &+= 1 }
    }

    private func fireGoalReached(at center: CGPoint) {
        if gameState.hapticsEnabled { Haptics.success() }
        AudioManager.shared.playWin(enabled: gameState.soundEnabled)
        goalBurst = GoalBurstEvent(center: center, start: .now)
    }

    /// Ball fell.  Intentionally NO sound — losing should never feel like a
    /// jump scare.  We use a double-tap medium haptic instead: a brief
    /// "tap-tap on the shoulder" that nudges the player back without
    /// startling them.  Also previous "thud" SystemSound bypassed silent mode,
    /// which the player understandably hated.
    private func fireFell() {
        if gameState.hapticsEnabled {
            Haptics.medium()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.09) {
                Haptics.medium()
            }
        }
        // Skip screen shake under Reduce Motion — sharp translation can
        // trigger discomfort for motion-sensitive users.
        if !reduceMotion { shakeTrigger &+= 1 }

        // Lives consumption — only modes whose lives policy is `.consume`,
        // and tutorial (L1-10) is always exempt.  ClimbMode consumes, so this
        // is unchanged today; endless/unlimited modes (Zen, Coin Pit) won't
        // burn a life on a fall.
        if activeMode.lives == .consume,
           !gameState.isTutorialLevel(gameState.currentLevel) {
            gameState.consumeLife()
        }

        // S1-T7 climb-fall funnel: every climb pit-fall (including the
        // tutorial L1–10 falls that skip `consumeLife` entirely) funnels the
        // fall event to GameState.  The funnel is mode-gated (`recordsClimbResult`),
        // fires `whimsy_gravity_check` on a level-1 fall, and resets the
        // no-fall clear streak for tutorial falls (S1-T1 left this reset to
        // this funnel; it's idempotent, so non-tutorial falls whose
        // `consumeLife` already reset the streak are a harmless no-op).
        gameState.recordClimbFall(level: gameState.currentLevel)

        // The current run is no longer a clean first attempt — a fall (or the
        // Replay/respawn that follows it) disqualifies `skill_first_try`.
        firstAttemptClean = false
    }

    private func fireCoinPickup() {
        if gameState.hapticsEnabled { Haptics.soft() }
        AudioManager.shared.playCoin(enabled: gameState.soundEnabled)
    }

    // MARK: - Coin Pit round simulation
    //
    // Driven once per physics tick while a Coin Pit round is live.  Releases
    // coins on a steady cadence (front-loaded so the last few seconds aren't
    // empty), advances each coin's fall, catches any that overlap the ball,
    // banks the haul as real currency, and ends the round on target-or-timeout.
    private func coinPitTick(ballPos: CGPoint, size: CGSize, dt: CGFloat) {
        // No clock, no rain until the round is bought on the stake overlay.
        guard coinPitStaked, let target = coinPitEffectiveTarget, !coinPitOver else { return }
        let now = Date.now

        // First tick of the round arms the clock and the release pacing.
        if coinPitDeadline == nil {
            coinPitDeadline    = now.addingTimeInterval(coinPitStakedDuration)
            coinPitLastRelease = now
        }

        // Drip the full target out over the first 85% of the round so the
        // closing seconds are about catching stragglers, not waiting on spawns.
        let interval = (coinPitStakedDuration * 0.85) / Double(target)
        if coinPitReleased < target,
           now.timeIntervalSince(coinPitLastRelease ?? now) >= interval {
            spawnFallingCoin(in: size)
            coinPitReleased   += 1
            coinPitLastRelease = now
        }

        // Advance falls, catch overlaps, cull off-screen coins in one pass.
        let r = effectiveBallRadius
        var survivors: [FallingCoin] = []
        survivors.reserveCapacity(fallingCoins.count)
        var caught = 0
        for var c in fallingCoins {
            c.y += c.vy * dt
            if hypot(ballPos.x - c.x, ballPos.y - c.y) < r + c.size / 2 {
                caught += 1
                continue
            }
            if c.y > size.height + c.size { continue }   // fell past the floor
            survivors.append(c)
        }
        fallingCoins = survivors

        if caught > 0 {
            coinPitScore += caught
            gameState.addCoins(caught * coinPitPayoutPerCoin * max(1, coinPitStakedMultiplier))
            fireCoinPickup()
        }

        // End on target reached or time up; freeze the field for the payout.
        if coinPitScore >= target || now >= (coinPitDeadline ?? now) {
            coinPitOver = true
            gameState.recordGoldRushCoins(coinPitScore)   // leaderboard + new-best bonus
            fallingCoins.removeAll()
        }
    }

    /// Drop a single coin from just above the top edge at a random x and speed.
    private func spawnFallingCoin(in size: CGSize) {
        let s: CGFloat = coinRadius * 2
        let margin = s
        let x  = CGFloat.random(in: margin...max(margin, size.width - margin))
        let vy = CGFloat.random(in: 240...430)
        fallingCoins.append(
            FallingCoin(x: x, y: -s, vy: vy, size: s,
                        phase: Double.random(in: 0...6.28))
        )
    }

    /// The raining coins.  Purely cosmetic — catching is resolved in the tick.
    private func fallingCoinLayer(geo: GeometryProxy) -> some View {
        ForEach(fallingCoins) { coin in
            SpinningCoinView(size: coin.size, phase: coin.phase)
                .position(x: coin.x, y: coin.y)
        }
    }

    // MARK: - Level clear handler

    /// Called when the ball reaches the goal.  Records the result, computes
    /// stars, awards currency-coins for newly-earned achievements, then
    /// transitions to .levelComplete.
    private func handleLevelClear(at center: CGPoint) {
        fireGoalReached(at: center)

        let elapsed = levelStartTime.map { Date.now.timeIntervalSince($0) } ?? 0
        let stars   = computeStars(elapsed: elapsed)

        // ── Challenge Track fast-path ───────────────────────────────────────
        if case .challengeTrack(let trackID) = activeMode.progression {
            let coinReward = coinsPickedThisAttempt.count * GameState.coinPerPickup
                           + GameState.coinPerClear
            if coinReward > 0 { gameState.addCoins(coinReward) }
            lastClearedTime           = elapsed
            lastClearedStars          = stars
            lastClearedCoinIndices    = coinsPickedThisAttempt
            lastClearedIsNewBestStars = true   // no persistent record; always "new"
            lastClearedCoinReward     = coinReward
            AnalyticsClient.shared.track(
                "track_level_cleared",
                properties: [
                    "track_id": .string(trackID),
                    "level":    .int(gameState.activeTrackLevel),
                    "stars":    .int(stars),
                    "time":     .double(elapsed),
                ]
            )
            if gameState.activeTrackLevel == 100 {
                AnalyticsClient.shared.track(
                    "track_completed",
                    properties: ["track_id": .string(trackID)]
                )
            }
            withAnimation(.easeIn(duration: 0.35)) { phase = .levelComplete }
            return
        }

        // ── Daily Challenge (one-shot) fast-path ───────────────────────────
        // The gauntlet plays generated maps that are NOT `currentLevel` — the
        // player's parked climb level.  Falling through to the climb logic
        // would stamp a bogus 3-star best + time onto that parked level
        // (daily layouts carry sentinel 999 s targets), pay its first-clear
        // bonus, and could bump `highestUnlocked` past the frontier.  A
        // sub-level clear only surfaces gauntlet progress; the day's coin
        // reward is banked once by `completeTodaysDailyChallenge()` when
        // "Finish" is tapped on the last sub-level (see advanceFromLevelClear).
        if case .oneShot = activeMode.progression {
            lastClearedTime           = elapsed
            lastClearedStars          = stars
            lastClearedCoinIndices    = coinsPickedThisAttempt
            lastClearedIsNewBestStars = false   // no persistent record; nothing to best
            lastClearedCoinReward     = 0       // day reward pays on completion, not per level
            AnalyticsClient.shared.track(
                "daily_challenge_level_cleared",
                properties: [
                    "sub_level": .int(gameState.dailyChallengeIndex),
                    "time":      .double(elapsed),
                ]
            )
            withAnimation(.easeIn(duration: 0.35)) { phase = .levelComplete }
            return
        }
        // ── Main climb (original logic below) ──────────────────────────────
        // Everything past this point writes persistent records against
        // `gameState.currentLevel` — only the climb's progression may.
        assert(activeMode.progression.recordsClimbResult,
               "mode \(activeMode.id) fell through to climb record-keeping")

        let level     = gameState.currentLevel
        let prevStars = gameState.stars(for: level)

        // Currency-coin reward.  Three sources (1.1):
        //
        //   1. Flat payment (`clearCoins(for:)` — 2/3/4 by the level's
        //      difficulty tier) — on the level's FIRST clear only.  A replay
        //      pays nothing flat.
        //
        //   2. Per-pickup (`coinPerPickup`) for each currency-coin grabbed
        //      this run.  Banked coins can't be re-picked (the pickup gate
        //      skips them), so each coin pays once across attempts.
        //
        //   3. Full-clear bonus (10/15/20 by tier) — once per level, on the
        //      run that first leaves it with three stars and every coin.
        //      Paid after `recordResult` below, which is what makes the
        //      level fully cleared.
        //
        // A perfect first clear of an easy level awards 2 + 3 + 10.
        // "First clear" is read BEFORE recordResult stamps the best time.
        let isFirstClear = gameState.time(for: level) == nil
        let newStars = max(0, stars - prevStars)
        // `coinReward` is the amount we add to the balance HERE.  The L1
        // tutorial may have already banked + credited the three coins at
        // the Phase-2→3 transition (`tutorialCoinBonus`); subtract that
        // portion so the player isn't paid twice in the same attempt.
        let coinReward = ClearRewards.flatPayment(levelAmount: GameState.clearCoins(for: level),
                                                  isFirstClear: isFirstClear)
                       + coinsPickedThisAttempt.count * GameState.coinPerPickup
                       - tutorialCoinBonus
        // `displayedCoinReward` is what the Level Clear screen shows
        // ("+N coins").  It surfaces the FULL haul from this attempt
        // — coinReward plus any tutorial bonus already paid out — so
        // a first L1 clear correctly reads "+5" (3 tutorial + 2 first
        // clear) instead of the bare "+2".
        let displayedCoinReward = coinReward + tutorialCoinBonus

        lastClearedTime           = elapsed
        lastClearedStars          = stars
        lastClearedCoinIndices    = coinsPickedThisAttempt
        lastClearedIsNewBestStars = stars > prevStars
        lastClearedCoinReward     = displayedCoinReward

        // S1-T7 run-lifecycle facts for the Skill trophies.  `pickupsThisRun`
        // is the currency coins banked in THIS attempt (already-banked coins
        // can't be re-picked, so a replay of a level whose coins are banked
        // reports a partial haul, correctly disqualifying `skill_spotless`).
        // `firstAttemptClean` is the transient armed flag (cleared by any fall
        // or re-spawn).  The funnel derives "no prior clear" itself, before it
        // stamps the best time, and owns both trophy decisions.
        gameState.recordResult(
            level: level,
            stars: stars,
            time:  elapsed,
            coinIndices: coinsPickedThisAttempt,
            firstAttemptClean: firstAttemptClean,
            pickupsThisRun: coinsPickedThisAttempt.count
        )
        if coinReward > 0 {
            gameState.addCoins(coinReward)
        }
        // Full-clear bonus: paid (and recorded as paid) inside GameState, once.
        let fullClearBonus = activeMode.id == "climb" ? gameState.payFullClearBonusIfDue(level: level) : 0
        lastClearedFullClearBonus = fullClearBonus
        lastClearedCoinReward     = displayedCoinReward + fullClearBonus
        // The route the marble took, ending on the goal.
        let routeProperties = finishedRoute(endingAt: PlayfieldPoint.fractions(of: center, in: arenaSize))

        var completeProperties: [String: AnyEncodable] = [
                "game_mode":     .string(activeMode.id),
                "tier":          .string(layout.tier.rawValue),
                "time":          .double(elapsed),
                "stars":         .int(stars),
                "prev_stars":    .int(prevStars),
                "new_stars":     .int(newStars),
                "coins_picked":  .int(coinsPickedThisAttempt.count),
                "coin_reward":   .int(coinReward + fullClearBonus),
                "is_new_best":   .bool(stars > prevStars),
                "is_tutorial":   .bool(gameState.isTutorialLevel(level)),
        ]
        for (key, value) in routeProperties { completeProperties[key] = value }
        AnalyticsClient.shared.track("level_complete", properties: completeProperties, level: level)

        // No rating request here: a rating is asked only when the player first
        // reaches level 15, 50 or 100, from `GameState.recordResult`.
        withAnimation(.easeIn(duration: 0.35)) { phase = .levelComplete }
    }

    /// 1 star for clearing, 2 if under target, 3 if under gold.
    private func computeStars(elapsed: TimeInterval) -> Int {
        if elapsed <= layout.goldTime   { return 3 }
        if elapsed <= layout.targetTime { return 2 }
        return 1
    }

    private func isInHole(position: CGPoint, size: CGSize) -> Bool {
        effectiveLayout.holeRects.contains { norm in
            CGRect(
                x: norm.origin.x * size.width,
                y: norm.origin.y * size.height,
                width: norm.width  * size.width,
                height: norm.height * size.height
            ).contains(position)
        }
    }
}

// ---------------------------------------------------------------------------
// SeededRNG — tiny deterministic generator (LCG) used by paper-texture
// overlays so specks/strokes land in the same place every redraw.
// ---------------------------------------------------------------------------
// ===========================================================================
// Shared cosmetic renderers — used by the game screen AND the loadout replay
// previews (LoadoutDiorama.swift), so a floor, pit, goal or boundary looks
// identical in both.  Moved out of BallGameView unchanged; they depend only on
// the Reduce Motion setting and the cosmetic being drawn.
// ===========================================================================

/// The animated overlay a floor draws over its base color (grass tufts, moon
/// craters, disco grid, …).  Draws nothing for flat floors.  Callers apply the
/// same Reduce Motion gating the game uses (see BallGameView.body).
struct FloorOverlayView: View {
    let floor: Floor
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.cosmeticMotion) private var cosmeticMotion
    /// A frozen Shop tile's hero instant (see CosmeticTileMotion).
    @Environment(\.cosmeticHeroTime) private var heroTime

    @ViewBuilder
    var body: some View {
        switch floor {
        case .grass:     grassFloorOverlay
        case .moon:      moonFloorOverlay
        case .disco:     discoFloorOverlay
        case .gridCity:  gridCityFloorOverlay
        case .moneyFull: moneyFloorOverlay
        case .brass:     brassFloorOverlay
        case .eclipse:   eclipseFloorOverlay
        case .aurora:    auroraShimmerOverlay
        // ── Quality round: Haunted / Cosmos / Lava Flow ──
        case .fog:       fogFloorOverlay
        case .midnight:  midnightStarsOverlay
        case .ember:     emberGlowOverlay
        // ── Water (quality round) ──
        case .shallows:  shallowsFloorOverlay
        case .overcast:  overcastFloorOverlay      // Storm set
        // — Standard audit: Ocean —
        case .openSea:   openSeaFloorOverlay
        // — End room gift (1.1) —
        case .waitingRoom: WaitingRoomFloorOverlay()
        default:         EmptyView()
        }
    }

    /// True for floors whose overlay the game hides under Reduce Motion
    /// (the others freeze their own clocks instead).  Disco left this list
    /// in the standard audit: its redrawn floor holds still cleanly.
    static func hiddenUnderReduceMotion(_ floor: Floor) -> Bool {
        floor == .eclipse
    }


    /// Shallows floor overlay (Water set) — sunlight on shallow water.  A net
    /// of soft bright lines (the light the surface throws on the sand) sways
    /// very slowly in two directions, and now and then a faint ripple ring
    /// opens and fades.  15 frames a second at most; under Reduce Motion the
    /// clock stops and the same light lies still.
    private var shallowsFloorOverlay: some View {
        TimelineView(.animation(minimumInterval: cosmeticMotion.frameInterval(1.0 / 15.0),
                                paused: reduceMotion || cosmeticMotion.isPaused(reduceMotion: reduceMotion))) { tl in
            Canvas { ctx, size in
                let t: Double = heroTime ?? (reduceMotion ? 0.0 : tl.date.timeIntervalSinceReferenceDate)
                let gap: CGFloat = 46
                let stepLen: CGFloat = 26
                let lineStyle = StrokeStyle(lineWidth: 2.2, lineCap: .round, lineJoin: .round)
                // Lines running across.
                var y: CGFloat = -gap
                var row: Double = 0
                while y < size.height + gap {
                    var p = Path()
                    var x: CGFloat = -stepLen
                    var first: Bool = true
                    while x <= size.width + stepLen {
                        let fx: Double = Double(x)
                        let dy: Double = sin(fx * 0.045 + t * 0.35 + row * 1.7) * 9.0
                            + sin(fx * 0.021 - t * 0.22 + row * 0.6) * 7.0
                        let pt = CGPoint(x: x, y: y + CGFloat(dy))
                        if first { p.move(to: pt); first = false } else { p.addLine(to: pt) }
                        x += stepLen
                    }
                    ctx.stroke(p, with: .color(Color.white.opacity(0.16)), style: lineStyle)
                    y += gap
                    row += 1
                }
                // Lines running down, fainter, so the two sets weave a net.
                var x2: CGFloat = -gap
                var col: Double = 0
                while x2 < size.width + gap {
                    var p = Path()
                    var yy: CGFloat = -stepLen
                    var first: Bool = true
                    while yy <= size.height + stepLen {
                        let fy: Double = Double(yy)
                        let dx: Double = sin(fy * 0.040 - t * 0.30 + col * 2.1) * 10.0
                            + sin(fy * 0.019 + t * 0.18 + col * 0.9) * 6.0
                        let pt = CGPoint(x: x2 + CGFloat(dx), y: yy)
                        if first { p.move(to: pt); first = false } else { p.addLine(to: pt) }
                        yy += stepLen
                    }
                    ctx.stroke(p, with: .color(Color.white.opacity(0.10)), style: lineStyle)
                    x2 += gap * 1.3
                    col += 1
                }
                // Slow ripple rings: three at a time, each opening over nine seconds.
                let period: Double = 9.0
                for k in 0..<3 {
                    let shifted: Double = t + Double(k) * 3.0
                    let cycle: Double = (shifted / period).rounded(.down)
                    let prog: Double = shifted / period - cycle
                    var rng = SeededRNG(seed: UInt64(max(0.0, cycle)) &* 0x9E37_79B1 &+ UInt64(k) &+ 7)
                    let cx: CGFloat = CGFloat(rng.nextUnit()) * size.width
                    let cy: CGFloat = CGFloat(rng.nextUnit()) * size.height
                    let r: CGFloat = 6 + CGFloat(prog) * 34
                    // Fades in and out, never above the floor's 16% line limit.
                    let alpha: Double = 0.16 * sin(prog * Double.pi)
                    ctx.stroke(Path(ellipseIn: CGRect(x: cx - r, y: cy - r * 0.6, width: r * 2, height: r * 1.2)),
                               with: .color(Color.white.opacity(alpha)), lineWidth: 1.2)
                }
            }
        }
        .allowsHitTesting(false)
    }

    /// Grass floor overlay (Golf) — a mown green.  Standard audit: the old
    /// floor was tufts of long grass swaying at 30 frames a second, which is
    /// a meadow, not a golf course.  This is closely mown turf: wide mowing
    /// stripes laid at a slant (alternately a touch lighter and darker), a
    /// fine stipple of blade tips, and a few small things to find — pitch
    /// marks, fallen leaves, a daisy or two, a lost tee.  Mown grass does not
    /// move, so it is still: one Canvas, no clock, the same under Reduce
    /// Motion.  All placement is seeded, so nothing shifts between frames.
    private var grassFloorOverlay: some View {
        Canvas { ctx, size in
            let w: CGFloat = size.width, h: CGFloat = size.height
            // Mowing stripes, slanted about 18 degrees.
            let band: CGFloat = 54
            let slant: CGFloat = h * 0.32
            var x: CGFloat = -slant - band
            var k: Int = 0
            while x < w + band {
                var stripe = Path()
                stripe.move(to: CGPoint(x: x + slant, y: 0))
                stripe.addLine(to: CGPoint(x: x + slant + band, y: 0))
                stripe.addLine(to: CGPoint(x: x + band, y: h))
                stripe.addLine(to: CGPoint(x: x, y: h))
                stripe.closeSubpath()
                ctx.fill(stripe, with: .color(k % 2 == 0 ? Color.white.opacity(0.060)
                                                         : Color.black.opacity(0.055)))
                x += band
                k += 1
            }
            // Blade-tip stipple: tiny ticks, darker and lighter.
            var rng = SeededRNG(seed: 0x60_1F_6A55)
            let dark = Color(red: 0.14, green: 0.36, blue: 0.10).opacity(0.30)
            let light = Color(red: 0.66, green: 0.86, blue: 0.42).opacity(0.26)
            let ticks: Int = min(900, Int(w * h / 520))
            for i in 0..<ticks {
                let px: CGFloat = CGFloat(rng.nextUnit()) * w
                let py: CGFloat = CGFloat(rng.nextUnit()) * h
                let len: CGFloat = 1.6 + CGFloat(rng.nextUnit()) * 1.6
                var tick = Path()
                tick.move(to: CGPoint(x: px, y: py))
                tick.addLine(to: CGPoint(x: px + len * 0.3, y: py - len))
                ctx.stroke(tick, with: .color(i % 3 == 0 ? light : dark), lineWidth: 0.7)
            }
            // Small things to find, a few per screen.
            var drng = SeededRNG(seed: 0x60_1F_D37A)
            let details: Int = max(4, min(14, Int(w * h / 42000)))
            for i in 0..<details {
                let px: CGFloat = (0.06 + 0.88 * CGFloat(drng.nextUnit())) * w
                let py: CGFloat = (0.06 + 0.88 * CGFloat(drng.nextUnit())) * h
                let rot: Double = drng.nextUnit() * 2.0 * .pi
                switch i % 4 {
                case 0:
                    // Pitch mark: a small dent, dark on one side, lit on the other.
                    let r: CGFloat = 3.2
                    ctx.fill(Path(ellipseIn: CGRect(x: px - r, y: py - r * 0.8, width: r * 2, height: r * 1.6)),
                             with: .color(Color(red: 0.10, green: 0.28, blue: 0.08).opacity(0.40)))
                    var lipArc = Path()
                    lipArc.addArc(center: CGPoint(x: px, y: py), radius: r, startAngle: .degrees(20),
                                  endAngle: .degrees(160), clockwise: false)
                    ctx.stroke(lipArc, with: .color(Color(red: 0.74, green: 0.92, blue: 0.50).opacity(0.45)),
                               lineWidth: 0.8)
                case 1:
                    // A fallen leaf.
                    let len: CGFloat = 5.5
                    let ax: CGFloat = CGFloat(cos(rot)) * len
                    let ay: CGFloat = CGFloat(sin(rot)) * len
                    let nx: CGFloat = -ay * 0.42, ny: CGFloat = ax * 0.42
                    var leaf = Path()
                    leaf.move(to: CGPoint(x: px - ax, y: py - ay))
                    leaf.addQuadCurve(to: CGPoint(x: px + ax, y: py + ay), control: CGPoint(x: px + nx, y: py + ny))
                    leaf.addQuadCurve(to: CGPoint(x: px - ax, y: py - ay), control: CGPoint(x: px - nx, y: py - ny))
                    ctx.fill(leaf, with: .color(Color(red: 0.72, green: 0.56, blue: 0.20).opacity(0.50)))
                    var rib = Path()
                    rib.move(to: CGPoint(x: px - ax, y: py - ay))
                    rib.addLine(to: CGPoint(x: px + ax, y: py + ay))
                    ctx.stroke(rib, with: .color(Color(red: 0.46, green: 0.32, blue: 0.10).opacity(0.50)), lineWidth: 0.5)
                case 2:
                    // A daisy: five tiny white petals round a yellow eye.
                    for q in 0..<5 {
                        let a: Double = rot + Double(q) / 5.0 * 2.0 * .pi
                        let cxp: CGFloat = px + CGFloat(cos(a)) * 2.4, cyp: CGFloat = py + CGFloat(sin(a)) * 2.4
                        ctx.fill(Path(ellipseIn: CGRect(x: cxp - 1.5, y: cyp - 1.5, width: 3, height: 3)),
                                 with: .color(Color.white.opacity(0.62)))
                    }
                    ctx.fill(Path(ellipseIn: CGRect(x: px - 1.3, y: py - 1.3, width: 2.6, height: 2.6)),
                             with: .color(Color(red: 0.98, green: 0.82, blue: 0.24).opacity(0.75)))
                default:
                    // A lost tee lying on its side: a peg with a cupped head.
                    let len: CGFloat = 7
                    let ax: CGFloat = CGFloat(cos(rot)) * len
                    let ay: CGFloat = CGFloat(sin(rot)) * len
                    var peg = Path()
                    peg.move(to: CGPoint(x: px - ax * 0.5, y: py - ay * 0.5))
                    peg.addLine(to: CGPoint(x: px + ax * 0.5, y: py + ay * 0.5))
                    ctx.stroke(peg.offsetBy(dx: 0.8, dy: 1.0), with: .color(Color.black.opacity(0.14)),
                               style: StrokeStyle(lineWidth: 1.4, lineCap: .round))
                    ctx.stroke(peg, with: .color(Color(red: 0.98, green: 0.96, blue: 0.90).opacity(0.70)),
                               style: StrokeStyle(lineWidth: 1.2, lineCap: .round))
                    let hx: CGFloat = px - ax * 0.5, hy: CGFloat = py - ay * 0.5
                    ctx.fill(Path(ellipseIn: CGRect(x: hx - 1.7, y: hy - 1.7, width: 3.4, height: 3.4)),
                             with: .color(Color(red: 0.98, green: 0.96, blue: 0.90).opacity(0.75)))
                }
            }
        }
        .allowsHitTesting(false)
    }

    /// Moon floor overlay (Space Travel bundle) — scatter of craters on
    /// the pale-grey regolith base.  Each crater is a darker disc with a
    /// lighter lower-rim crescent so it reads as a shallow bowl lit from
    /// the upper-left.  The rim light now drifts very slowly around each
    /// bowl (a sun-angle parallax feel) and a thin veil of star-glint
    /// dust twinkles across the regolith.  Under Reduce Motion the drift
    /// amplitude is zero and the dust is skipped — the frozen frame is
    /// exactly the old static crater field.  Deterministic seeded
    /// placement so craters don't shift between frames.
    private var moonFloorOverlay: some View {
        TimelineView(.animation(minimumInterval: cosmeticMotion.frameInterval(1.0 / 12.0), paused: cosmeticMotion.isPaused(reduceMotion: reduceMotion))) { tl in
            Canvas { ctx, size in
                let t: Double = heroTime ?? (reduceMotion ? 0.0 : tl.date.timeIntervalSinceReferenceDate)
                var rng = SeededRNG(seed: 0x5EED_0C24)
                // ~one crater per 5500 sqpt — sparse so it reads as terrain.
                let craterCount = max(8, Int(size.width * size.height / 5500))
                let floorBase = Color(red: 0.62, green: 0.62, blue: 0.66)
                for _ in 0..<craterCount {
                    let cx = CGFloat(rng.nextUnit()) * size.width
                    let cy = CGFloat(rng.nextUnit()) * size.height
                    // Small craters only (quality standard R7): a crater must never be
                    // mistaken for a pit, so they stay shallow, pale and under ~38 pt.
                    let r  = 5 + CGFloat(rng.nextUnit()) * 14
                    // Slow shadow drift — phase from position (not rand())
                    // so the RNG sequence, and thus the crater layout,
                    // matches the old static render exactly.  Zero at t=0.
                    let dPhase: Double = Double(cx) * 0.05 + Double(cy) * 0.03
                    let drift: Double = reduceMotion ? 0.0 : sin(t * 0.12 + dPhase) * 14.0
                    let shadeDX: CGFloat = reduceMotion ? 0.0 : CGFloat(sin(t * 0.12 + dPhase)) * r * 0.06
                    // Crater bowl — slightly darker than the regolith.
                    ctx.fill(
                        Path(ellipseIn: CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2)),
                        with: .radialGradient(
                            Gradient(colors: [
                                floorBase.opacity(0.0),
                                Color(red: 0.44, green: 0.44, blue: 0.48).opacity(0.40),
                            ]),
                            center: CGPoint(x: cx + shadeDX, y: cy),
                            startRadius: r * 0.30,
                            endRadius:   r
                        )
                    )
                    // Dark inner shadow (upper-left, where the wall faces away).
                    ctx.stroke(
                        Path(ellipseIn: CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2)),
                        with: .color(Color(red: 0.34, green: 0.34, blue: 0.38).opacity(0.28)),
                        lineWidth: 1.0
                    )
                    // Bright lower-right rim crescent (sunlit far wall) —
                    // its arc swings gently with the drifting sun angle.
                    var rim = Path()
                    rim.addArc(center: CGPoint(x: cx, y: cy), radius: r * 0.96,
                               startAngle: .degrees(20 + drift), endAngle: .degrees(150 + drift), clockwise: false)
                    ctx.stroke(rim, with: .color(Color.white.opacity(0.30)), lineWidth: 1.0)
                }

                // Small loose rocks with a short shadow, and a few fine
                // surface cracks — details that reward a close look.
                var rrng = SeededRNG(seed: 0x400D_0C24)
                let rockCount = max(6, Int(size.width * size.height / 9000))
                for _ in 0..<rockCount {
                    let rx: CGFloat = CGFloat(rrng.nextUnit()) * size.width
                    let ry: CGFloat = CGFloat(rrng.nextUnit()) * size.height
                    let rr: CGFloat = 1.2 + CGFloat(rrng.nextUnit()) * 1.8
                    ctx.fill(Path(ellipseIn: CGRect(x: rx - rr + 1.4, y: ry - rr * 0.5 + 1.2, width: rr * 2.4, height: rr * 1.1)),
                             with: .color(Color(red: 0.25, green: 0.25, blue: 0.30).opacity(0.22)))
                    ctx.fill(Path(ellipseIn: CGRect(x: rx - rr, y: ry - rr * 0.8, width: rr * 2, height: rr * 1.6)),
                             with: .color(Color(red: 0.50, green: 0.50, blue: 0.54).opacity(0.85)))
                    ctx.fill(Path(ellipseIn: CGRect(x: rx - rr * 0.6, y: ry - rr * 0.7, width: rr, height: rr * 0.7)),
                             with: .color(Color.white.opacity(0.30)))
                }
                let crackCount = max(3, Int(size.width * size.height / 26000))
                for _ in 0..<crackCount {
                    var px: CGFloat = CGFloat(rrng.nextUnit()) * size.width
                    var py: CGFloat = CGFloat(rrng.nextUnit()) * size.height
                    var crack = Path()
                    crack.move(to: CGPoint(x: px, y: py))
                    let heading: Double = rrng.nextUnit() * 6.283
                    for _ in 0..<4 {
                        let turn: Double = heading + (rrng.nextUnit() - 0.5) * 1.2
                        px += CGFloat(cos(turn)) * 9
                        py += CGFloat(sin(turn)) * 9
                        crack.addLine(to: CGPoint(x: px, y: py))
                    }
                    ctx.stroke(crack, with: .color(Color(red: 0.36, green: 0.36, blue: 0.40).opacity(0.30)),
                               style: StrokeStyle(lineWidth: 0.7, lineCap: .round, lineJoin: .round))
                }

                // Star-glint dust — tiny bright specks in the regolith that
                // catch the light and twinkle, drifting almost imperceptibly.
                // Motion-only, so skipped under Reduce Motion.
                if !reduceMotion {
                    var dust = ctx
                    dust.blendMode = .plusLighter
                    var drng = SeededRNG(seed: 0xD057_FADE)
                    let dustCount = 16
                    for i in 0..<dustCount {
                        let gx0: CGFloat = CGFloat(drng.nextUnit()) * size.width
                        let gy0: CGFloat = CGFloat(drng.nextUnit()) * size.height
                        let gPhase: Double = drng.nextUnit() * 6.28
                        let gx: CGFloat = gx0 + CGFloat(sin(t * 0.05 + gPhase)) * 6
                        let gy: CGFloat = gy0 + CGFloat(cos(t * 0.04 + gPhase)) * 4
                        let twinkle: Double = 0.5 + 0.5 * sin(t * 2.4 + Double(i) * 2.3)
                        let gr: CGFloat = 0.7 + CGFloat(drng.nextUnit()) * 0.9
                        dust.fill(
                            Path(ellipseIn: CGRect(x: gx - gr, y: gy - gr, width: gr * 2, height: gr * 2)),
                            with: .color(Color.white.opacity(0.10 + 0.30 * twinkle)))
                    }
                }
            }
        }
        .allowsHitTesting(false)
    }

    /// Disco floor overlay (Nightclub) — a dark glass dance floor.  Standard
    /// audit: the old floor was a full screen of bright squares running
    /// through the whole spectrum every three seconds, which hid coins and
    /// pits and was hard to look at.  Now the floor is dark glass panels
    /// with thin gutters and a faint sheen along each top edge; about one
    /// panel in three glows softly from below in magenta, cyan or violet,
    /// each rising and falling on its own slow cycle (14 to 22 seconds) and
    /// never brighter than about 16%.  Twelve frames a second.  Under Reduce
    /// Motion the clock stops and the lit panels hold still.
    private var discoFloorOverlay: some View {
        TimelineView(.animation(minimumInterval: cosmeticMotion.frameInterval(1.0 / 12.0),
                                paused: reduceMotion || cosmeticMotion.isPaused(reduceMotion: reduceMotion))) { tl in
            Canvas { ctx, size in
                let t: Double = heroTime ?? (reduceMotion ? 0.0 : tl.date.timeIntervalSinceReferenceDate)
                let cell: CGFloat = 62
                let gutter: CGFloat = 1.5
                let cols: Int = Int(ceil(size.width / cell))
                let rows: Int = Int(ceil(size.height / cell))
                let glows: [Color] = [Color(red: 1.00, green: 0.24, blue: 0.70),
                                      Color(red: 0.24, green: 0.84, blue: 1.00),
                                      Color(red: 0.62, green: 0.36, blue: 1.00)]
                var light = ctx
                light.blendMode = .plusLighter
                for row in 0..<rows {
                    for col in 0..<cols {
                        let hsh: Double = abs(sin(Double(col) * 12.9898 + Double(row) * 78.233) * 43758.5453)
                            .truncatingRemainder(dividingBy: 1.0)
                        let rect = CGRect(x: CGFloat(col) * cell + gutter, y: CGFloat(row) * cell + gutter,
                                          width: cell - gutter * 2, height: cell - gutter * 2)
                        let panel = Path(roundedRect: rect, cornerRadius: 2)
                        // The glass panel: a shade lighter than the gutters.
                        ctx.fill(panel, with: .color(Color.white.opacity(0.030 + 0.020 * hsh)))
                        // A faint sheen along its top edge.
                        var edge = Path()
                        edge.move(to: CGPoint(x: rect.minX + 3, y: rect.minY + 1.2))
                        edge.addLine(to: CGPoint(x: rect.maxX - 3, y: rect.minY + 1.2))
                        ctx.stroke(edge, with: .color(Color.white.opacity(0.07)), lineWidth: 0.8)
                        // About one panel in three is lit from below, in turn.
                        guard hsh < 0.34 else { continue }
                        let period: Double = 14.0 + 8.0 * (hsh / 0.34)
                        let wave: Double = max(0.0, sin(t * 2.0 * .pi / period + hsh * 61.0))
                        let level: Double = wave * wave
                        guard level > 0.02 else { continue }
                        let color: Color = glows[Int(hsh / 0.34 * 2.999)]
                        light.fill(panel, with: .radialGradient(
                            Gradient(colors: [color.opacity(0.16 * level), color.opacity(0.07 * level)]),
                            center: CGPoint(x: rect.midX, y: rect.midY),
                            startRadius: 0, endRadius: cell * 0.72))
                        light.stroke(panel, with: .color(color.opacity(0.14 * level)), lineWidth: 1)
                    }
                }
            }
        }
    }

    /// Open Sea floor overlay (Ocean) — deep water seen from above.  Long
    /// swell lines cross the screen and drift very slowly (about 4 points a
    /// second); here and there a short white cap of foam rises and fades on
    /// its own 10-to-16-second cycle; and one small school of fish passes
    /// as dark shapes just under the surface, taking over a minute to
    /// cross.  Everything is kept faint (no line brighter than about 14%)
    /// so pits, coins and the goal stand out.  Twelve frames a second; under
    /// Reduce Motion the clock stops and the sea lies still.
    private var openSeaFloorOverlay: some View {
        TimelineView(.animation(minimumInterval: cosmeticMotion.frameInterval(1.0 / 12.0),
                                paused: reduceMotion || cosmeticMotion.isPaused(reduceMotion: reduceMotion))) { tl in
            Canvas { ctx, size in
                let t: Double = heroTime ?? (reduceMotion ? 0.0 : tl.date.timeIntervalSinceReferenceDate)
                let w: CGFloat = size.width, h: CGFloat = size.height
                // Lighter and darker reaches of water (still).
                var prng = SeededRNG(seed: 0x0CEA_0001)
                let patches: Int = max(3, min(9, Int(w * h / 60000)))
                for i in 0..<patches {
                    let px: CGFloat = CGFloat(prng.nextUnit()) * w
                    let py: CGFloat = CGFloat(prng.nextUnit()) * h
                    let pr: CGFloat = 90 + CGFloat(prng.nextUnit()) * 110
                    let tone: Color = i % 2 == 0 ? Color(red: 0.30, green: 0.66, blue: 0.80).opacity(0.10)
                                                 : Color(red: 0.00, green: 0.04, blue: 0.12).opacity(0.16)
                    ctx.fill(Path(ellipseIn: CGRect(x: px - pr, y: py - pr * 0.6, width: pr * 2, height: pr * 1.2)),
                             with: .radialGradient(Gradient(colors: [tone, .clear]),
                                                   center: CGPoint(x: px, y: py), startRadius: 0, endRadius: pr))
                }
                // Swell lines: long, gently waved, drifting down the screen.
                let gap: CGFloat = 46
                let drift: CGFloat = CGFloat((t * 4.0).truncatingRemainder(dividingBy: Double(gap)))
                let lines: Int = Int(ceil(h / gap)) + 2
                let segs: Int = max(8, Int(w / 28))
                for li in 0..<lines {
                    let baseY: CGFloat = CGFloat(li - 1) * gap + drift
                    let ph: Double = Double(li) * 1.7
                    var swell = Path()
                    for sx in 0...segs {
                        let u: Double = Double(sx) / Double(segs)
                        let x: CGFloat = CGFloat(u) * w
                        let y: CGFloat = baseY + CGFloat(sin(u * 5.2 + ph) * 5.0 + sin(u * 11.0 + ph * 0.6) * 2.0)
                            + CGFloat(u) * 14
                        if sx == 0 { swell.move(to: CGPoint(x: x, y: y)) } else { swell.addLine(to: CGPoint(x: x, y: y)) }
                    }
                    ctx.stroke(swell.offsetBy(dx: 0, dy: 2.2),
                               with: .color(Color(red: 0.00, green: 0.05, blue: 0.14).opacity(0.14)), lineWidth: 2.2)
                    ctx.stroke(swell, with: .color(Color(red: 0.62, green: 0.88, blue: 0.96).opacity(li % 2 == 0 ? 0.12 : 0.08)),
                               lineWidth: 1.1)
                }
                // Whitecaps: short arcs of foam that rise and fade in place.
                var frng = SeededRNG(seed: 0x0CEA_F0A3)
                let caps: Int = max(4, min(22, Int(w * h / 16000)))
                for _ in 0..<caps {
                    let fx: CGFloat = CGFloat(frng.nextUnit()) * w
                    let fy: CGFloat = CGFloat(frng.nextUnit()) * h
                    let period: Double = 10.0 + frng.nextUnit() * 6.0
                    let phase: Double = frng.nextUnit() * 2.0 * .pi
                    let len: CGFloat = 9 + CGFloat(frng.nextUnit()) * 9
                    let lift: Double = max(0.0, sin(t * 2.0 * .pi / period + phase))
                    let a: Double = lift * lift * 0.16
                    guard a > 0.01 else { continue }
                    var cap = Path()
                    cap.move(to: CGPoint(x: fx - len, y: fy + 1.5))
                    cap.addQuadCurve(to: CGPoint(x: fx + len, y: fy + 1.5), control: CGPoint(x: fx, y: fy - 3.5))
                    ctx.stroke(cap, with: .color(Color.white.opacity(a)),
                               style: StrokeStyle(lineWidth: 1.4, lineCap: .round))
                }
                // One small school of fish, just under the surface.
                let cross: Double = (t / 75.0).truncatingRemainder(dividingBy: 1.0)
                let sxp: CGFloat = -40 + CGFloat(cross) * (w + 80)
                let syp: CGFloat = h * 0.62 + CGFloat(sin(cross * 2.0 * .pi)) * h * 0.05
                let fishInk = Color(red: 0.00, green: 0.06, blue: 0.14).opacity(0.22)
                let school: [(CGFloat, CGFloat)] = [(0, 0), (-11, 5), (-9, -6), (-21, 1), (-19, 9), (-30, -3)]
                for (ox, oy) in school {
                    var fish = Path()
                    fish.addEllipse(in: CGRect(x: sxp + ox - 4, y: syp + oy - 1.5, width: 8, height: 3))
                    fish.move(to: CGPoint(x: sxp + ox - 3.5, y: syp + oy))
                    fish.addLine(to: CGPoint(x: sxp + ox - 6.5, y: syp + oy - 2))
                    fish.addLine(to: CGPoint(x: sxp + ox - 6.5, y: syp + oy + 2))
                    fish.closeSubpath()
                    ctx.fill(fish, with: .color(fishInk))
                }
            }
        }
        .allowsHitTesting(false)
    }

    /// Grid City floor overlay (Neon City bundle) — a synthwave neon
    /// perspective grid.  Horizontal lines bunch toward a horizon set at
    /// ~38% screen height (above it, a magenta→indigo sky glow); below,
    /// vertical lines fan out from the vanishing point toward the bottom
    /// edge, and horizontal lines spaced by a perspective curve recede to
    /// the horizon and scroll slowly toward the viewer.  Magenta + cyan
    /// glowing gridlines on near-black.  Under Reduce Motion the scroll
    /// freezes (the grid stays put) so it's safe and still textured.
    /// Overcast (Storm set) — a dark storm sky seen from above: cloud billows
    /// rolling very slowly, faint driving rain, and rarely (every 7–12 s) a
    /// soft flash with a real forked bolt somewhere in the cloud.  Kept low in
    /// contrast so pits, coins and the goal stay easy to see.  Under Reduce
    /// Motion the clock stops: still cloud and rain, no flash.
    private var overcastFloorOverlay: some View {
        // Floors are capped at 15 frames a second (quality standard).
        TimelineView(.animation(minimumInterval: cosmeticMotion.frameInterval(1.0 / 15.0),
                                paused: reduceMotion || cosmeticMotion.isPaused(reduceMotion: reduceMotion))) { tl in
            Canvas { ctx, size in
                let t: Double = heroTime ?? (reduceMotion ? 0.0 : tl.date.timeIntervalSinceReferenceDate)
                let rect = CGRect(origin: .zero, size: size)
                let area: CGFloat = size.width * size.height
                let cloudCount: Int = min(40, max(8, Int(area / 8000)))
                StormArt.clouds(ctx, in: rect, t: t, seed: 0x0FE6_CA57, count: cloudCount,
                                blob: 62, speed: 4.0, lightAlpha: 0.09, darkAlpha: 0.20)
                // Rain on the floor is a faint, slow veil: sparse streaks that
                // drift rather than race, so nothing on the largest surface
                // can be tracked by eye or flickers at the frame cap.
                let rainCount: Int = min(30, max(5, Int(area / 11000)))
                StormArt.rain(ctx, in: rect, t: t, seed: 0x0FE6_7A1D, count: rainCount, length: 11,
                              alpha: 0.10, speed: 38, width: 0.8)
                // No flash on a frozen tile or under Reduce Motion.
                let strike = StormArt.strike(t, seed: 0.62, frozen: false,
                                             still: reduceMotion || heroTime != nil)
                if strike.level > 0.02 {
                    ctx.fill(Path(rect), with: .color(StormArt.glow.opacity(0.06 * strike.level)))
                    var rng = SeededRNG(seed: strike.id &* 7919 &+ 5)
                    let x0: CGFloat = size.width * CGFloat(0.15 + 0.70 * rng.nextUnit())
                    let y0: CGFloat = size.height * CGFloat(0.05 + 0.55 * rng.nextUnit())
                    let x1: CGFloat = x0 + CGFloat(rng.nextUnit() - 0.5) * size.width * 0.45
                    let y1: CGFloat = y0 + size.height * CGFloat(0.16 + 0.12 * rng.nextUnit())
                    StormArt.drawBolt(ctx, from: CGPoint(x: x0, y: y0), to: CGPoint(x: x1, y: y1),
                                      seed: strike.id, level: strike.level * 0.50, width: 1.5)
                }
            }
        }
    }

    private var gridCityFloorOverlay: some View {
        TimelineView(.animation(minimumInterval: cosmeticMotion.frameInterval(1.0 / 15.0), paused: cosmeticMotion.isPaused(reduceMotion: reduceMotion))) { tl in
            Canvas { ctx, size in
                let t: Double = heroTime ?? (reduceMotion ? 0.0 : tl.date.timeIntervalSinceReferenceDate)
                let w = size.width, h = size.height
                let horizonY = h * 0.38
                let vpX = w / 2                       // vanishing point x

                // Sky glow above the horizon — magenta high → indigo low.
                ctx.fill(
                    Path(CGRect(x: 0, y: 0, width: w, height: horizonY)),
                    with: .linearGradient(
                        Gradient(colors: [
                            Color(red: 0.06, green: 0.015, blue: 0.12),
                            Color(red: 0.20, green: 0.03, blue: 0.22),
                            Color(red: 0.55, green: 0.12, blue: 0.42).opacity(0.38),
                        ]),
                        startPoint: .zero, endPoint: CGPoint(x: 0, y: horizonY)))
                // A bright neon sun-line right on the horizon.
                var hline = Path()
                hline.move(to: CGPoint(x: 0, y: horizonY))
                hline.addLine(to: CGPoint(x: w, y: horizonY))
                // Kept well under a coin's brightness so the horizon never
                // competes with pits, coins or the goal (quality standard R7).
                ctx.stroke(hline, with: .color(Color(red: 1.0, green: 0.45, blue: 0.95).opacity(0.42)),
                           lineWidth: 1.4)

                let cyan    = Color(red: 0.20, green: 0.95, blue: 1.0)
                let magenta = Color(red: 1.0,  green: 0.30, blue: 0.85)

                // Vertical lines fanning from the vanishing point to the
                // bottom edge.  Evenly spaced along the bottom; all meet at
                // (vpX, horizonY).
                let verticals = 14
                for i in 0...verticals {
                    let f = CGFloat(i) / CGFloat(verticals)
                    let bottomX = (f - 0.5) * w * 2.2 + vpX   // spread wider than screen
                    var p = Path()
                    p.move(to: CGPoint(x: vpX, y: horizonY))
                    p.addLine(to: CGPoint(x: bottomX, y: h))
                    ctx.stroke(p, with: .color(cyan.opacity(0.10)), lineWidth: 1.4)
                    ctx.stroke(p, with: .color(cyan.opacity(0.34)), lineWidth: 0.6)
                }

                // Horizontal lines receding to the horizon, spaced by a
                // perspective curve and scrolling toward the viewer.  We
                // parametrize by k in [0,1): depth = fract(k + scroll); the
                // screen y uses a 1/(1-depth) falloff so lines bunch near
                // the horizon and spread near the bottom.
                let rows = 16
                // The rows creep toward the viewer, about one row every 12
                // seconds (was 3.5 s), so nothing on the floor can be tracked
                // by eye (quality standard R6: under ~8 pt/s).
                let scroll = (t * 0.0052).truncatingRemainder(dividingBy: 1.0 / Double(rows))
                for i in 0..<rows {
                    let depth = (Double(i) / Double(rows) + scroll).truncatingRemainder(dividingBy: 1.0)
                    // Perspective: depth 0 = horizon, depth 1 = bottom edge.
                    let persp = pow(depth, 2.2)                // ease so near rows are far apart
                    let y = horizonY + CGFloat(persp) * (h - horizonY)
                    guard y > horizonY && y <= h else { continue }
                    var p = Path()
                    p.move(to: CGPoint(x: 0, y: y))
                    p.addLine(to: CGPoint(x: w, y: y))
                    // Nearer rows are brighter / thicker.
                    let near = CGFloat(persp)
                    ctx.stroke(p, with: .color(magenta.opacity(0.10 + 0.24 * Double(near))),
                               lineWidth: 0.6 + 1.0 * near)
                }
            }
        }
    }

    /// Money Full floor (top-coin-pack ($49.99) IAP secret) — a dense, overlapping tiling
    /// of $100 bills laid out brick-fashion so they read as a heaped stack.
    /// Static + deterministic, so it renders identically every frame.
    private var moneyFloorOverlay: some View {
        Canvas { ctx, size in
            let w = size.width, h = size.height
            let billW: CGFloat = 150, billH: CGFloat = 66
            let stepX = billW * 0.72            // horizontal overlap
            let stepY = billH * 0.62            // vertical overlap
            let cols = Int(ceil(w / stepX)) + 2
            let rows = Int(ceil(h / stepY)) + 2
            // Top-to-bottom, left-to-right: later bills overlap earlier ones, so
            // the stack reads with each bill layered over the one above it.
            for row in 0..<rows {
                let oy = CGFloat(row) * stepY - billH * 0.3
                let rowOffset: CGFloat = (row % 2 == 0) ? 0 : stepX * 0.5
                for col in 0..<cols {
                    let ox = CGFloat(col) * stepX - billW * 0.4 - rowOffset
                    drawHundred(ctx, CGRect(x: ox, y: oy, width: billW, height: billH))
                }
            }
        }
    }

    /// One $100 bill for the Money Full floor — green paper with a drop shadow
    /// (to lift it off the stack below), an inner frame, a centre portrait oval,
    /// and "100" in two opposite corners.
    private func drawHundred(_ ctx: GraphicsContext, _ rect: CGRect) {
        let paper  = Color(red: 0.62, green: 0.78, blue: 0.62)
        let paperD = Color(red: 0.40, green: 0.60, blue: 0.45)
        let ink    = Color(red: 0.11, green: 0.33, blue: 0.21)
        let r = min(rect.width, rect.height) * 0.10
        // Drop shadow under this bill so it sits above the row beneath it.
        ctx.fill(Path(roundedRect: rect.offsetBy(dx: 1.5, dy: 2.5), cornerRadius: r),
                 with: .color(.black.opacity(0.18)))
        let bill = Path(roundedRect: rect, cornerRadius: r)
        ctx.fill(bill, with: .linearGradient(Gradient(colors: [paper, paperD]),
            startPoint: CGPoint(x: rect.minX, y: rect.minY),
            endPoint:   CGPoint(x: rect.minX, y: rect.maxY)))
        ctx.stroke(bill, with: .color(ink.opacity(0.6)), lineWidth: 1.2)
        // Inner frame.
        ctx.stroke(Path(roundedRect: rect.insetBy(dx: rect.width * 0.05, dy: rect.height * 0.10),
                        cornerRadius: r * 0.6),
                   with: .color(ink.opacity(0.32)), lineWidth: 0.8)
        // Centre portrait oval.
        let ow = rect.width * 0.26, oh = rect.height * 0.62
        let oc = CGRect(x: rect.midX - ow / 2, y: rect.midY - oh / 2, width: ow, height: oh)
        ctx.fill(Path(ellipseIn: oc), with: .color(paperD.opacity(0.7)))
        ctx.stroke(Path(ellipseIn: oc), with: .color(ink.opacity(0.5)), lineWidth: 0.8)
        // "100" in two opposite corners.
        let label = ctx.resolve(
            Text("100").font(.system(size: rect.height * 0.24, weight: .heavy, design: .rounded))
                .foregroundStyle(ink.opacity(0.72)))
        let ix = rect.width * 0.17, iy = rect.height * 0.27
        ctx.draw(label, at: CGPoint(x: rect.minX + ix, y: rect.minY + iy), anchor: .center)
        ctx.draw(label, at: CGPoint(x: rect.maxX - ix, y: rect.maxY - iy), anchor: .center)
    }

    /// Brass Works floor overlay (Clockwork bundle) — riveted brass/bronze
    /// plating laid out as a seamed grid of plates, each with a rivet at its
    /// corners and a faint engraved cog outline, over a warm metallic sheen.
    /// The engraved cogs now slowly ROTATE — alternating direction like a
    /// meshed gear train — and a bright highlight band travels diagonally
    /// across the plating.  Under Reduce Motion the clock freezes at t=0
    /// (cogs at their original angle) and the traveling sheen is skipped,
    /// so the frozen frame is exactly the old static plating.
    /// Deterministic seeded placement so it doesn't shift between frames.
    private var brassFloorOverlay: some View {
        TimelineView(.animation(minimumInterval: cosmeticMotion.frameInterval(1.0 / 30.0), paused: cosmeticMotion.isPaused(reduceMotion: reduceMotion))) { tl in
            Canvas { ctx, size in
                let t: Double = heroTime ?? (reduceMotion ? 0.0 : tl.date.timeIntervalSinceReferenceDate)
                let w = size.width, h = size.height

                // Warm metallic sheen — a soft diagonal highlight band.
                ctx.fill(
                    Path(CGRect(x: 0, y: 0, width: w, height: h)),
                    with: .linearGradient(
                        Gradient(colors: [
                            Color(red: 0.62, green: 0.45, blue: 0.20).opacity(0.0),
                            Color(red: 0.92, green: 0.74, blue: 0.40).opacity(0.30),
                            Color(red: 0.40, green: 0.27, blue: 0.10).opacity(0.30),
                        ]),
                        startPoint: CGPoint(x: 0, y: 0),
                        endPoint:   CGPoint(x: w, y: h)))

                // Seamed plates.
                let plate: CGFloat = 96
                let seam   = Color(red: 0.22, green: 0.14, blue: 0.05).opacity(0.55)
                let groove = Color(red: 0.98, green: 0.84, blue: 0.50).opacity(0.30)
                let rivet  = Color(red: 0.98, green: 0.86, blue: 0.52)
                let rivetD = Color(red: 0.40, green: 0.26, blue: 0.10)
                let cog    = Color(red: 0.30, green: 0.20, blue: 0.08).opacity(0.28)

                let cols = Int(ceil(w / plate))
                let rows = Int(ceil(h / plate))
                var rng = SeededRNG(seed: 0xB8A5_5C06)
                for row in 0..<rows {
                    for col in 0..<cols {
                        let x = CGFloat(col) * plate
                        let y = CGFloat(row) * plate
                        let rect = CGRect(x: x, y: y, width: plate, height: plate)
                        // Plate seam (dark groove + bright highlight just inside).
                        ctx.stroke(Path(rect), with: .color(seam), lineWidth: 2.0)
                        ctx.stroke(Path(rect.insetBy(dx: 1.5, dy: 1.5)), with: .color(groove), lineWidth: 0.8)

                        // Faint engraved cog outline in the plate centre on
                        // some plates — slowly turning, alternating direction
                        // checkerboard-fashion like a meshed gear train.  The
                        // spin term is 0 at t=0, so Reduce Motion shows the
                        // cogs at their original engraved angle.
                        if rng.nextUnit() < 0.55 {
                            let ccx = x + plate / 2
                            let ccy = y + plate / 2
                            let cr  = plate * 0.26
                            let dir: Double = ((row + col) % 2 == 0) ? 1.0 : -1.0
                            let spin: Double = t * 0.22 * dir
                            let teeth = 10
                            var p = Path()
                            let n = teeth * 2
                            for k in 0..<n {
                                let a: Double = Double(k) / Double(n) * 2 * .pi + spin
                                let rad = (k % 2 == 0) ? cr : cr * 0.78
                                let pt = CGPoint(x: ccx + CGFloat(cos(a)) * rad, y: ccy + CGFloat(sin(a)) * rad)
                                if k == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
                            }
                            p.closeSubpath()
                            ctx.stroke(p, with: .color(cog), lineWidth: 1.2)
                            let hr = cr * 0.30
                            ctx.stroke(Path(ellipseIn: CGRect(x: ccx - hr, y: ccy - hr, width: hr * 2, height: hr * 2)),
                                       with: .color(cog), lineWidth: 1.0)
                        }

                        // Rivets at the four plate corners.
                        let rr: CGFloat = 3.0
                        for (rx, ry) in [(x + 7, y + 7), (x + plate - 7, y + 7),
                                         (x + 7, y + plate - 7), (x + plate - 7, y + plate - 7)] {
                            ctx.fill(Path(ellipseIn: CGRect(x: rx - rr, y: ry - rr, width: rr * 2, height: rr * 2)),
                                with: .radialGradient(Gradient(colors: [rivet, rivetD]),
                                    center: CGPoint(x: rx - rr * 0.3, y: ry - rr * 0.3),
                                    startRadius: 0, endRadius: rr))
                        }
                    }
                }

                // Traveling sheen — a soft diagonal light band that sweeps
                // across the plating, like lamplight gliding over polished
                // brass.  Motion-only, so skipped under Reduce Motion.
                if !reduceMotion {
                    var shine = ctx
                    shine.blendMode = .plusLighter
                    // Band position cycles along the w+h diagonal span.
                    let span: CGFloat = w + h
                    let prog: Double = (t * 0.055).truncatingRemainder(dividingBy: 1.0)
                    let bandC: CGFloat = CGFloat(prog) * (span + 320) - 160
                    let bandHalf: CGFloat = 90
                    var band = Path()
                    band.move(to:    CGPoint(x: bandC - bandHalf, y: 0))
                    band.addLine(to: CGPoint(x: bandC + bandHalf, y: 0))
                    band.addLine(to: CGPoint(x: bandC + bandHalf - h, y: h))
                    band.addLine(to: CGPoint(x: bandC - bandHalf - h, y: h))
                    band.closeSubpath()
                    shine.fill(band, with: .linearGradient(
                        Gradient(stops: [
                            .init(color: Color(red: 1.0, green: 0.88, blue: 0.55).opacity(0.0),  location: 0.0),
                            .init(color: Color(red: 1.0, green: 0.88, blue: 0.55).opacity(0.14), location: 0.5),
                            .init(color: Color(red: 1.0, green: 0.88, blue: 0.55).opacity(0.0),  location: 1.0),
                        ]),
                        startPoint: CGPoint(x: bandC - bandHalf, y: 0),
                        endPoint:   CGPoint(x: bandC + bandHalf, y: 0)))
                }
            }
        }
        .allowsHitTesting(false)
    }

    /// Eclipse floor (Eclipse bundle) — a faint starfield with a large dark
    /// moon disc occluding a glowing golden corona ring, hung in the upper sky.
    /// The corona slowly pulses.  Full-screen overlay.
    private var eclipseFloorOverlay: some View {
        TimelineView(.animation(minimumInterval: cosmeticMotion.frameInterval(1.0 / 30.0), paused: cosmeticMotion.isPaused(reduceMotion: reduceMotion))) { tl in
            Canvas { ctx, size in
                let t: Double  = (heroTime ?? tl.date.timeIntervalSinceReferenceDate)
                let cx = size.width * 0.5
                let cy = size.height * 0.30
                let r  = min(size.width, size.height) * 0.16
                let pulse = 1.0 + 0.06 * sin(t * 1.4)

                // Faint static star specks.
                var rng = SeededRNG(seed: 0xEC11_9523)
                let stars = max(24, Int(size.width * size.height / 5200))
                for _ in 0..<stars {
                    let sx = CGFloat(rng.nextUnit()) * size.width
                    let sy = CGFloat(rng.nextUnit()) * size.height
                    let sr = 0.5 + CGFloat(rng.nextUnit()) * 1.1
                    ctx.fill(Path(ellipseIn: CGRect(x: sx - sr, y: sy - sr, width: sr * 2, height: sr * 2)),
                             with: .color(Color.white.opacity(0.10 + 0.18 * rng.nextUnit())))
                }

                // Broad soft corona glow.
                let glowR = r * 3.2 * CGFloat(pulse)
                ctx.fill(Path(ellipseIn: CGRect(x: cx - glowR, y: cy - glowR, width: glowR * 2, height: glowR * 2)),
                    with: .radialGradient(Gradient(stops: [
                        .init(color: Color(red: 1.0, green: 0.80, blue: 0.36).opacity(0.0),  location: 0.40),
                        .init(color: Color(red: 1.0, green: 0.80, blue: 0.36).opacity(0.30), location: 0.52),
                        .init(color: Color(red: 1.0, green: 0.66, blue: 0.22).opacity(0.0),  location: 0.80),
                    ]),
                    center: CGPoint(x: cx, y: cy), startRadius: 0, endRadius: glowR))

                // Bright corona ring + dark occluding moon.
                let ringR = r * 1.14
                ctx.stroke(Path(ellipseIn: CGRect(x: cx - ringR, y: cy - ringR, width: ringR * 2, height: ringR * 2)),
                           with: .color(Color(red: 1.0, green: 0.86, blue: 0.42).opacity(0.85)),
                           lineWidth: max(2, r * 0.10))
                ctx.fill(Path(ellipseIn: CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2)),
                         with: .color(Color(red: 0.02, green: 0.02, blue: 0.05)))
            }
        }
    }

    // ── Quality round ───────────────────────────────────────────────────────
    // Aurora floor (Aurora set) — a DARK night sky crossed by a few faint,
    // sparse ribbons of light that undulate very slowly, over a handful of
    // dim still stars.  (The full curtains of light now fill the Aurora pit.)
    // Under Reduce Motion the ribbons hold still.
    private var auroraShimmerOverlay: some View {
        TimelineView(.animation(minimumInterval: cosmeticMotion.frameInterval(1.0 / 15.0),
                                paused: reduceMotion || cosmeticMotion.isPaused(reduceMotion: reduceMotion))) { tl in
            Canvas { ctx, size in
                let t: Double = heroTime ?? (reduceMotion ? 0.0 : tl.date.timeIntervalSinceReferenceDate)
                let w: CGFloat = size.width
                let h: CGFloat = size.height

                // Dim, still stars.
                var rng = SeededRNG(seed: 0xA020_0F10)
                let starCount: Int = max(10, Int(w * h / 9000))
                for _ in 0..<starCount {
                    let sx: CGFloat = CGFloat(rng.nextUnit()) * w
                    let sy: CGFloat = CGFloat(rng.nextUnit()) * h
                    let sr: CGFloat = 0.5 + CGFloat(rng.nextUnit()) * 0.6
                    let sa: Double = 0.18 + rng.nextUnit() * 0.22
                    ctx.fill(Path(ellipseIn: CGRect(x: sx - sr, y: sy - sr, width: sr * 2, height: sr * 2)),
                             with: .color(Color.white.opacity(sa)))
                }

                // Three sparse ribbons: (y fraction, hue, phase, speed, tilt).
                let ribbons: [(Double, Double, Double, Double, Double)] = [
                    (0.20, 0.42, 0.0, 0.11, 0.10),
                    (0.52, 0.50, 2.1, 0.08, -0.14),
                    (0.80, 0.74, 4.4, 0.10, 0.06),
                ]
                var glow = ctx
                glow.blendMode = .plusLighter
                let steps: Int = 28
                for (yf, hue, ph, spd, tilt) in ribbons {
                    var path = Path()
                    for sIdx in 0...steps {
                        let xf: Double = Double(sIdx) / Double(steps)
                        let wave1: Double = sin(xf * 5.2 + t * spd + ph) * 0.045
                        let wave2: Double = sin(xf * 11.0 - t * spd * 0.7 + ph * 1.7) * 0.015
                        let yy: Double = yf + (xf - 0.5) * tilt + wave1 + wave2
                        let pt = CGPoint(x: w * CGFloat(xf), y: h * CGFloat(yy))
                        if sIdx == 0 { path.move(to: pt) } else { path.addLine(to: pt) }
                    }
                    let col = Color(hue: hue, saturation: 0.70, brightness: 1.0)
                    let breathe: Double = 0.75 + 0.25 * sin(t * spd * 1.9 + ph)
                    let fade = Gradient(stops: [
                        .init(color: col.opacity(0.0), location: 0.0),
                        .init(color: col.opacity(1.0), location: 0.3),
                        .init(color: col.opacity(0.7), location: 0.7),
                        .init(color: col.opacity(0.0), location: 1.0),
                    ])
                    let shade = GraphicsContext.Shading.linearGradient(
                        fade, startPoint: .zero, endPoint: CGPoint(x: w, y: 0))
                    var wide = glow
                    wide.opacity = 0.05 * breathe
                    wide.stroke(path, with: shade,
                                style: StrokeStyle(lineWidth: 26, lineCap: .round, lineJoin: .round))
                    var mid = glow
                    mid.opacity = 0.09 * breathe
                    mid.stroke(path, with: shade,
                               style: StrokeStyle(lineWidth: 9, lineCap: .round, lineJoin: .round))
                    var core = glow
                    core.opacity = 0.16 * breathe
                    core.stroke(path, with: shade,
                                style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
                }
            }
        }
        .allowsHitTesting(false)
    }

    // Midnight floor (Cosmos set) — space black scattered with small stars
    // that twinkle slowly, each on its own lazy clock, over two very faint
    // clouds of dust.  Stars stay small and dim so coins, pits and the goal
    // read clearly.  Under Reduce Motion the stars hold still.
    private var midnightStarsOverlay: some View {
        TimelineView(.animation(minimumInterval: cosmeticMotion.frameInterval(1.0 / 10.0),
                                paused: reduceMotion || cosmeticMotion.isPaused(reduceMotion: reduceMotion))) { tl in
            Canvas { ctx, size in
                let t: Double = heroTime ?? (reduceMotion ? 0.0 : tl.date.timeIntervalSinceReferenceDate)
                let w: CGFloat = size.width
                let h: CGFloat = size.height

                // Faint dust clouds: (x, y, radius fraction, color).
                let clouds: [(CGFloat, CGFloat, CGFloat, Color)] = [
                    (0.28, 0.30, 0.55, Color(red: 0.30, green: 0.22, blue: 0.60)),
                    (0.74, 0.72, 0.60, Color(red: 0.12, green: 0.28, blue: 0.55)),
                ]
                for (fx, fy, fr, col) in clouds {
                    let c = CGPoint(x: w * fx, y: h * fy)
                    let cr: CGFloat = max(w, h) * fr * 0.5
                    ctx.fill(Path(ellipseIn: CGRect(x: c.x - cr, y: c.y - cr * 0.7, width: cr * 2, height: cr * 1.4)),
                             with: .radialGradient(Gradient(colors: [col.opacity(0.10), .clear]),
                                                   center: c, startRadius: 0, endRadius: cr))
                }

                var rng = SeededRNG(seed: 0x51A2_5001)
                let count: Int = max(24, Int(w * h / 1500))
                let cool = Color(red: 0.72, green: 0.82, blue: 1.00)
                let warm = Color(red: 1.00, green: 0.90, blue: 0.76)
                for i in 0..<count {
                    let x: CGFloat = CGFloat(rng.nextUnit()) * w
                    let y: CGFloat = CGFloat(rng.nextUnit()) * h
                    let kind: Double = rng.nextUnit()
                    let phase: Double = rng.nextUnit() * 6.283
                    let speed: Double = 0.25 + rng.nextUnit() * 0.55
                    let base: Double = 0.25 + rng.nextUnit() * 0.40
                    let twinkle: Double = 0.62 + 0.38 * sin(t * speed + phase)
                    let alpha: Double = base * twinkle
                    let r: CGFloat = kind > 0.94 ? 1.25 : (kind > 0.60 ? 0.80 : 0.55)
                    let pick: Double = (Double(i) * 0.618).truncatingRemainder(dividingBy: 1.0)
                    let col: Color = pick < 0.60 ? Color.white : (pick < 0.85 ? cool : warm)
                    ctx.fill(Path(ellipseIn: CGRect(x: x - r, y: y - r, width: r * 2, height: r * 2)),
                             with: .color(col.opacity(alpha)))
                    if kind > 0.94 {
                        // The few brighter stars carry a thin four-point glint.
                        let len: CGFloat = r * 3.2
                        var glint = Path()
                        glint.move(to: CGPoint(x: x - len, y: y))
                        glint.addLine(to: CGPoint(x: x + len, y: y))
                        glint.move(to: CGPoint(x: x, y: y - len))
                        glint.addLine(to: CGPoint(x: x, y: y + len))
                        ctx.stroke(glint, with: .color(col.opacity(alpha * 0.55)), lineWidth: 0.5)
                    }
                }
            }
        }
        .allowsHitTesting(false)
    }

    // Fog floor (Haunted set) — dark, damp flagstones with moss in the
    // joints, a few fallen leaves, hairline cracks and a cobweb in two
    // corners; pale fog drifts slowly over parts of it.  Under Reduce Motion
    // the fog holds still.
    private var fogFloorOverlay: some View {
        TimelineView(.animation(minimumInterval: cosmeticMotion.frameInterval(1.0 / 15.0),
                                paused: reduceMotion || cosmeticMotion.isPaused(reduceMotion: reduceMotion))) { tl in
            Canvas { ctx, size in
                let t: Double = heroTime ?? (reduceMotion ? 0.0 : tl.date.timeIntervalSinceReferenceDate)
                let w: CGFloat = size.width
                let h: CGFloat = size.height
                var rng = SeededRNG(seed: 0xF06_F100)

                // Flagstones: rows of uneven stones, each joint a faint light
                // line with a dark shadow beside it.
                let jointLight = Color(white: 0.80).opacity(0.055)
                let jointDark = Color.black.opacity(0.30)
                let rowH: CGFloat = 54
                var y: CGFloat = 0
                while y < h + rowH {
                    var row = Path()
                    row.move(to: CGPoint(x: 0, y: y))
                    row.addLine(to: CGPoint(x: w, y: y))
                    ctx.stroke(row, with: .color(jointDark), lineWidth: 1.4)
                    var rowLight = Path()
                    rowLight.move(to: CGPoint(x: 0, y: y + 1.2))
                    rowLight.addLine(to: CGPoint(x: w, y: y + 1.2))
                    ctx.stroke(rowLight, with: .color(jointLight), lineWidth: 0.8)
                    var x: CGFloat = -CGFloat(rng.nextUnit()) * 60
                    while x < w {
                        x += 58 + CGFloat(rng.nextUnit()) * 52
                        let lean: CGFloat = CGFloat(rng.nextUnit() - 0.5) * 5
                        var joint = Path()
                        joint.move(to: CGPoint(x: x, y: y))
                        joint.addLine(to: CGPoint(x: x + lean, y: y + rowH))
                        ctx.stroke(joint, with: .color(jointDark), lineWidth: 1.2)
                        var jl = Path()
                        jl.move(to: CGPoint(x: x + 1.1, y: y))
                        jl.addLine(to: CGPoint(x: x + lean + 1.1, y: y + rowH))
                        ctx.stroke(jl, with: .color(jointLight), lineWidth: 0.7)
                    }
                    y += rowH
                }

                // Moss blotches along the joints.
                let moss = Color(red: 0.20, green: 0.34, blue: 0.22)
                let mossCount: Int = max(6, Int(w * h / 14000))
                let rowCount: Double = Double(h / rowH)
                for _ in 0..<mossCount {
                    let mx: CGFloat = CGFloat(rng.nextUnit()) * w
                    let rowIndex: Int = Int(rng.nextUnit() * rowCount)
                    let my: CGFloat = CGFloat(rowIndex + 1) * rowH
                    let mr: CGFloat = 5 + CGFloat(rng.nextUnit()) * 9
                    ctx.fill(Path(ellipseIn: CGRect(x: mx - mr, y: my - mr * 0.45, width: mr * 2, height: mr * 0.9)),
                             with: .color(moss.opacity(0.24)))
                }

                // Hairline cracks.
                let crackCount: Int = max(3, Int(w * h / 60000))
                for _ in 0..<crackCount {
                    var cx: CGFloat = CGFloat(rng.nextUnit()) * w
                    var cy: CGFloat = CGFloat(rng.nextUnit()) * h
                    var crack = Path()
                    crack.move(to: CGPoint(x: cx, y: cy))
                    for _ in 0..<4 {
                        cx += CGFloat(rng.nextUnit() - 0.3) * 14
                        cy += 4 + CGFloat(rng.nextUnit()) * 9
                        crack.addLine(to: CGPoint(x: cx, y: cy))
                    }
                    ctx.stroke(crack, with: .color(Color.black.opacity(0.38)), lineWidth: 0.7)
                }

                // Fallen leaves.
                let leafCount: Int = max(5, Int(w * h / 26000))
                let leafA = Color(red: 0.42, green: 0.30, blue: 0.20)
                let leafB = Color(red: 0.32, green: 0.31, blue: 0.24)
                for i in 0..<leafCount {
                    let lx: CGFloat = CGFloat(rng.nextUnit()) * w
                    let ly: CGFloat = CGFloat(rng.nextUnit()) * h
                    let ang: Double = rng.nextUnit() * 6.283
                    let len: CGFloat = 6 + CGFloat(rng.nextUnit()) * 4
                    let tip = CGPoint(x: lx + CGFloat(cos(ang)) * len, y: ly + CGFloat(sin(ang)) * len)
                    let nx: CGFloat = CGFloat(-sin(ang)) * len * 0.36
                    let ny: CGFloat = CGFloat(cos(ang)) * len * 0.36
                    let midPt = CGPoint(x: (lx + tip.x) / 2, y: (ly + tip.y) / 2)
                    var leaf = Path()
                    leaf.move(to: CGPoint(x: lx, y: ly))
                    leaf.addQuadCurve(to: tip, control: CGPoint(x: midPt.x + nx, y: midPt.y + ny))
                    leaf.addQuadCurve(to: CGPoint(x: lx, y: ly), control: CGPoint(x: midPt.x - nx, y: midPt.y - ny))
                    let leafColor: Color = i % 2 == 0 ? leafA : leafB
                    ctx.fill(leaf, with: .color(leafColor.opacity(0.55)))
                }

                // A cobweb in the top-left and bottom-right corners.
                let web = Color.white.opacity(0.11)
                let corners: [(CGPoint, Double)] = [
                    (CGPoint(x: 0, y: 0), 0.0),
                    (CGPoint(x: w, y: h), Double.pi),
                ]
                for (corner, turn) in corners {
                    let spokes: Int = 5
                    let reach: CGFloat = 52
                    var ends: [CGPoint] = []
                    for k in 0..<spokes {
                        let a: Double = turn + Double(k) / Double(spokes - 1) * Double.pi / 2
                        let e = CGPoint(x: corner.x + CGFloat(cos(a)) * reach, y: corner.y + CGFloat(sin(a)) * reach)
                        ends.append(e)
                        var spoke = Path()
                        spoke.move(to: corner)
                        spoke.addLine(to: e)
                        ctx.stroke(spoke, with: .color(web), lineWidth: 0.5)
                    }
                    for ring in 1...3 {
                        let f: CGFloat = CGFloat(ring) / 3.4
                        var thread = Path()
                        for k in 0..<spokes {
                            let pt = CGPoint(x: corner.x + (ends[k].x - corner.x) * f,
                                             y: corner.y + (ends[k].y - corner.y) * f)
                            if k == 0 {
                                thread.move(to: pt)
                            } else {
                                let prev = CGPoint(x: corner.x + (ends[k - 1].x - corner.x) * f,
                                                   y: corner.y + (ends[k - 1].y - corner.y) * f)
                                let mx: CGFloat = (prev.x + pt.x) / 2
                                let my: CGFloat = (prev.y + pt.y) / 2
                                let sag = CGPoint(x: mx + (corner.x - mx) * 0.16, y: my + (corner.y - my) * 0.16)
                                thread.addQuadCurve(to: pt, control: sag)
                            }
                        }
                        ctx.stroke(thread, with: .color(web), lineWidth: 0.5)
                    }
                }

                // Drifting fog — a few wide, soft banks that slide slowly
                // across, some one way and some the other, breathing a little.
                let fogColor = Color(red: 0.72, green: 0.80, blue: 0.78)
                var frng = SeededRNG(seed: 0xF06_F200)
                let banks: Int = max(5, min(9, Int(h / 110)))
                for i in 0..<banks {
                    let lane: CGFloat = (CGFloat(i) + CGFloat(frng.nextUnit())) / CGFloat(banks) * h
                    let rx: CGFloat = 95 + CGFloat(frng.nextUnit()) * 80
                    let ry: CGFloat = rx * (0.28 + CGFloat(frng.nextUnit()) * 0.12)
                    let direction: Double = i % 2 == 0 ? 1.0 : -1.0
                    let speed: Double = (3.0 + frng.nextUnit() * 5.0) * direction
                    let span: Double = Double(w + rx * 2)
                    let start: Double = frng.nextUnit() * span
                    var travel: Double = (start + t * speed).truncatingRemainder(dividingBy: span)
                    if travel < 0 { travel += span }
                    let fx: CGFloat = CGFloat(travel) - rx
                    // Wide glow over a floor: kept under ~10% strength (R7).
                    let breath: Double = 0.075 + 0.025 * sin(t * 0.21 + Double(i) * 1.9)
                    for lobe in 0..<2 {
                        let ox: CGFloat = lobe == 0 ? 0 : rx * 0.55
                        let oy: CGFloat = lobe == 0 ? 0 : -ry * 0.35
                        let lr: CGFloat = lobe == 0 ? rx : rx * 0.62
                        let c = CGPoint(x: fx + ox, y: lane + oy)
                        ctx.fill(Path(ellipseIn: CGRect(x: c.x - lr, y: c.y - ry, width: lr * 2, height: ry * 2)),
                                 with: .radialGradient(Gradient(colors: [fogColor.opacity(breath), .clear]),
                                                       center: c, startRadius: 0, endRadius: lr))
                    }
                }
            }
        }
        .allowsHitTesting(false)
    }

    // Ember floor (Lava Flow set) — the glow under the cooled crust: soft
    // pools of orange light at some of the fissure junctions, each pulsing
    // on its own slow clock.  The crust and the fissures themselves are the
    // still texture in PaperFloorOverlayView (same geometry: EmberFloorArt).
    // Under Reduce Motion the glow holds still.
    private var emberGlowOverlay: some View {
        TimelineView(.animation(minimumInterval: cosmeticMotion.frameInterval(1.0 / 10.0),
                                paused: reduceMotion || cosmeticMotion.isPaused(reduceMotion: reduceMotion))) { tl in
            Canvas { ctx, size in
                let t: Double = heroTime ?? (reduceMotion ? 0.0 : tl.date.timeIntervalSinceReferenceDate)
                let cell: CGFloat = EmberFloorArt.cell
                let cols: Int = Int(size.width / cell) + 2
                let rows: Int = Int(size.height / cell) + 2
                var glow = ctx
                glow.blendMode = .plusLighter
                let hot = Color(red: 1.00, green: 0.42, blue: 0.08)
                for j in 0...rows {
                    for i in 0...cols where EmberFloorArt.glows(i, j) {
                        let v = EmberFloorArt.vertex(i, j)
                        // Wide glow over a floor stays under ~10% strength.
                        let pulse: Double = 0.065 + 0.025 * sin(t * 0.45 + EmberFloorArt.phase(i, j))
                        let gr: CGFloat = cell * 0.58
                        glow.fill(Path(ellipseIn: CGRect(x: v.x - gr, y: v.y - gr, width: gr * 2, height: gr * 2)),
                                  with: .radialGradient(Gradient(colors: [hot.opacity(pulse), .clear]),
                                                        center: v, startRadius: 0, endRadius: gr))
                    }
                }
            }
        }
        .allowsHitTesting(false)
    }
}

/// Shared geometry for the Ember floor (Lava Flow): a jittered grid whose
/// edges are the fissures between cooled basalt plates.  Pure functions of
/// the grid position, so the still crust and the moving glow always agree.
enum EmberFloorArt {
    static let cell: CGFloat = 78

    static func hash(_ i: Int, _ j: Int, _ k: Int) -> Double {
        let v: Double = sin(Double(i) * 127.1 + Double(j) * 311.7 + Double(k) * 74.7) * 43758.5453
        return v - v.rounded(.down)
    }
    static func vertex(_ i: Int, _ j: Int) -> CGPoint {
        let jx: CGFloat = CGFloat(hash(i, j, 1) - 0.5) * cell * 0.62
        let jy: CGFloat = CGFloat(hash(i, j, 2) - 0.5) * cell * 0.62
        return CGPoint(x: CGFloat(i - 1) * cell + jx, y: CGFloat(j - 1) * cell + jy)
    }
    /// Whether the edge leaving (i, j) to the right (dir 0) or downward
    /// (dir 1) is an open, glowing fissure (otherwise a hairline crack).
    /// About one edge in six: a few glowing fissures per screen-width, not a
    /// net across the whole floor (quality standard: floor details are sparse).
    static func open(_ i: Int, _ j: Int, _ dir: Int) -> Bool { hash(i, j, 3 + dir) < 0.17 }
    /// A vertex glows only where a fissure actually leaves it.
    static func glows(_ i: Int, _ j: Int) -> Bool { open(i, j, 0) || open(i, j, 1) }
    static func phase(_ i: Int, _ j: Int) -> Double { hash(i, j, 9) * 6.283 }
}

/// The animated overlay a pit draws over its base color (flames, clouds,
/// ripples, …).  Draws nothing for flat pits.  The game skips these under
/// Reduce Motion.
struct PitOverlayView: View {
    let pit: Pit
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.cosmeticMotion) private var cosmeticMotion
    /// A frozen Shop tile's hero instant (see CosmeticTileMotion).
    @Environment(\.cosmeticHeroTime) private var heroTime

    @ViewBuilder
    var body: some View {
        switch pit {
        case .evil:      evilPitOverlay
        case .sky:       skyPitOverlay
        case .pond:      pondPitOverlay
        case .space:     spacePitOverlay
        case .eclipse:   eclipsePitOverlay
        case .nightclub: nightclubPitOverlay
        case .graveyard: graveyardPitOverlay
        case .aurora:    auroraPitOverlay
        // ── Quality round: Cosmos ──
        case .midnight:  moonlitPitOverlay
        case .maelstrom: maelstromPitOverlay      // Storm set
        case .vent:      ventPitOverlay       // Quality round: Abyssal Depths
        case .tidePool:  tidePoolPitOverlay   // Quality-standard audit: Citrus
        case .waitingRoom: WaitingRoomPitOverlay()   // End room gift (1.1)
        default:
            if pit.hasDrawnArt { staticPitArt } else { EmptyView() }
        }
    }


    /// Evil pit (Lava Flow) — a demon's pit.  Basalt ledges step down into
    /// the dark, each lip lined with a glowing lava seam; deep in the
    /// blackness a pair of ember eyes blinks slowly and a few sparks rise.
    /// Drawn art (PitArt.drawEvil), so it shows under Reduce Motion too,
    /// holding still.
    private var evilPitOverlay: some View {
        TimelineView(.animation(minimumInterval: cosmeticMotion.frameInterval(1.0 / 20.0),
                                paused: reduceMotion || cosmeticMotion.isPaused(reduceMotion: reduceMotion))) { tl in
            Canvas { ctx, size in
                let t: Double = heroTime ?? (reduceMotion ? 0.0 : tl.date.timeIntervalSinceReferenceDate)
                PitArt.drawEvil(in: &ctx, size: size, t: t, still: reduceMotion)
            }
        }
        .allowsHitTesting(false)
    }

    /// Moonlit pit (Cosmos) — a moonlit well: pale stone at the rim stepping
    /// down through blue shadow to still, dark water where a crescent of
    /// moonlight shimmers.  Holds still under Reduce Motion.
    private var moonlitPitOverlay: some View {
        TimelineView(.animation(minimumInterval: cosmeticMotion.frameInterval(1.0 / 15.0),
                                paused: reduceMotion || cosmeticMotion.isPaused(reduceMotion: reduceMotion))) { tl in
            Canvas { ctx, size in
                let t: Double = heroTime ?? (reduceMotion ? 0.0 : tl.date.timeIntervalSinceReferenceDate)
                PitArt.drawMoonlit(in: &ctx, size: size, t: t)
            }
        }
        .allowsHitTesting(false)
    }

    /// Sky pit — vertical sky-blue gradient with white cloud blobs
    /// drifting from left to right.  Each cloud is several overlapping
    /// circles for a fluffy silhouette; opacity is high enough to
    /// read against the darker pit context while remaining clearly a
    /// "look down at the sky" effect.
    private var skyPitOverlay: some View {
        TimelineView(.animation(minimumInterval: cosmeticMotion.frameInterval(1.0 / 30.0), paused: cosmeticMotion.isPaused(reduceMotion: reduceMotion))) { tl in
            Canvas { ctx, size in
                let t: Double = (heroTime ?? tl.date.timeIntervalSinceReferenceDate)

                // Sky gradient — deeper blue at top, paler at bottom.
                ctx.fill(
                    Path(CGRect(x: 0, y: 0, width: size.width, height: size.height)),
                    with: .linearGradient(
                        Gradient(colors: [
                            Color(red: 0.40, green: 0.66, blue: 0.94),
                            Color(red: 0.72, green: 0.88, blue: 1.00),
                        ]),
                        startPoint: .zero,
                        endPoint:   CGPoint(x: 0, y: size.height)
                    )
                )

                // Drifting clouds — count scales with pit width so
                // there's always something on screen.  Each cloud's
                // x-position loops via modulo over twice the pit
                // width (off-screen entry + exit).
                let cloudCount = max(2, Int(size.width / 60))
                for i in 0..<cloudCount {
                    let seed = Double(i) * 1.31 + 0.4
                    let speed = 0.06 + (Double(i % 3)) * 0.02
                    let xPhase = (t * speed + seed).truncatingRemainder(dividingBy: 1.0)
                    let cx = size.width * CGFloat(xPhase) * 1.4 - size.width * 0.2
                    let cyN = 0.20 + 0.55 * (sin(seed * 3) * 0.5 + 0.5)
                    let cy = size.height * CGFloat(cyN)
                    let baseR = min(size.width, size.height) * CGFloat(0.10 + 0.04 * Double(i % 3))
                    // 5 overlapping circles → cumulus silhouette.
                    let offsets: [(CGFloat, CGFloat)] = [
                        (-1.4,  0.0), (-0.6, -0.6), (0.0, -0.4), (0.6, -0.6), (1.4, 0.0),
                    ]
                    for off in offsets {
                        let rx = cx + baseR * off.0
                        let ry = cy + baseR * off.1
                        ctx.fill(
                            Path(ellipseIn: CGRect(x: rx - baseR, y: ry - baseR,
                                                   width: baseR * 2, height: baseR * 2)),
                            with: .color(Color.white.opacity(0.78))
                        )
                    }
                }
            }
        }
    }

    /// Pond pit (Golf) — the water hazard.  Standard audit: the old pit was
    /// a flat top-to-bottom gradient with busy caustics and no dark middle.
    /// Now a grass bank at the rim steps down over a sand shelf into teal
    /// water that darkens to near-black, with a lily pad by the bank and one
    /// slow, dim ripple.  Drawn art (PitArt.drawPond): shows under Reduce
    /// Motion too, holding still.
    private var pondPitOverlay: some View {
        TimelineView(.animation(minimumInterval: cosmeticMotion.frameInterval(1.0 / 20.0),
                                paused: reduceMotion || cosmeticMotion.isPaused(reduceMotion: reduceMotion))) { tl in
            Canvas { ctx, size in
                let t: Double = heroTime ?? (reduceMotion ? 0.0 : tl.date.timeIntervalSinceReferenceDate)
                PitArt.drawPond(in: &ctx, size: size, t: t)
            }
        }
        .allowsHitTesting(false)
    }

    /// Space pit (Space Travel bundle) — a deep-void starfield.  A
    /// faint nebula gradient sits behind ~40 stars that twinkle (each
    /// star's brightness oscillates on its own phase).  A couple of
    /// stars are larger "bright" stars with a cross-glint.  Star
    /// positions are seeded so they stay put; only brightness animates.
    private var spacePitOverlay: some View {
        TimelineView(.animation(minimumInterval: cosmeticMotion.frameInterval(1.0 / 30.0), paused: cosmeticMotion.isPaused(reduceMotion: reduceMotion))) { tl in
            Canvas { ctx, size in
                let t: Double = (heroTime ?? tl.date.timeIntervalSinceReferenceDate)

                // Void background — near-black with a faint purple/blue
                // nebula wash diagonally across.
                ctx.fill(
                    Path(CGRect(x: 0, y: 0, width: size.width, height: size.height)),
                    with: .linearGradient(
                        Gradient(colors: [
                            Color(red: 0.02, green: 0.02, blue: 0.08),
                            Color(red: 0.08, green: 0.04, blue: 0.16),
                            Color(red: 0.02, green: 0.03, blue: 0.10),
                        ]),
                        startPoint: .zero,
                        endPoint:   CGPoint(x: size.width, y: size.height)
                    )
                )

                // Starfield — seeded positions, animated twinkle.
                var rng = SeededRNG(seed: 0x57A4_F1E1)
                let starCount = max(20, Int(size.width * size.height / 900))
                for i in 0..<starCount {
                    let sx = CGFloat(rng.nextUnit()) * size.width
                    let sy = CGFloat(rng.nextUnit()) * size.height
                    let baseR = 0.6 + CGFloat(rng.nextUnit()) * 1.4
                    let phase = rng.nextUnit() * 6.28
                    let twinkle = 0.45 + 0.55 * (0.5 + 0.5 * sin(t * 2.2 + phase))
                    ctx.fill(
                        Path(ellipseIn: CGRect(x: sx - baseR, y: sy - baseR,
                                               width: baseR * 2, height: baseR * 2)),
                        with: .color(Color.white.opacity(twinkle))
                    )
                    // Every ~7th star gets a soft glow + glint cross.
                    if i % 7 == 0 {
                        let glowR = baseR * 4
                        ctx.fill(
                            Path(ellipseIn: CGRect(x: sx - glowR, y: sy - glowR,
                                                   width: glowR * 2, height: glowR * 2)),
                            with: .radialGradient(
                                Gradient(colors: [
                                    Color(red: 0.70, green: 0.85, blue: 1.00).opacity(0.35 * twinkle),
                                    .clear,
                                ]),
                                center: CGPoint(x: sx, y: sy),
                                startRadius: 0, endRadius: glowR
                            )
                        )
                    }
                }

                // Shooting star — every ~3.5s a streak crosses the void on a
                // diagonal, leaving a fading tail.  `cycle` is the time since
                // the last launch; we only draw during its brief flight.
                let period = 3.5
                let cycle  = t.truncatingRemainder(dividingBy: period)
                if cycle < 0.9 {
                    let prog = CGFloat(cycle / 0.9)
                    // Seed start position off the launch index so successive
                    // shooting stars take different paths.
                    var sRng = SeededRNG(seed: UInt64(t / period) &* 0x2545_F491 | 1)
                    let startX = CGFloat(sRng.nextUnit()) * size.width
                    let startY = CGFloat(sRng.nextUnit()) * size.height * 0.4
                    let dx = size.width * 0.7, dy = size.height * 0.5
                    let hx = startX + dx * prog
                    let hy = startY + dy * prog
                    var streak = ctx
                    streak.blendMode = .plusLighter
                    // Tail — a short line behind the head.
                    var tail = Path()
                    tail.move(to: CGPoint(x: hx - dx * 0.10, y: hy - dy * 0.10))
                    tail.addLine(to: CGPoint(x: hx, y: hy))
                    streak.stroke(tail,
                        with: .color(Color.white.opacity(Double(0.8 * (1 - prog)))),
                        lineWidth: 1.6)
                    // Head glow.
                    let hr: CGFloat = 2.2
                    streak.fill(
                        Path(ellipseIn: CGRect(x: hx - hr, y: hy - hr, width: hr * 2, height: hr * 2)),
                        with: .color(Color.white.opacity(Double(1 - prog))))
                }
            }
        }
    }

    /// Eclipse pit (Eclipse bundle) — a mini eclipse in the death zone: a dark
    /// core ringed by a pulsing golden corona over a near-black void.  A second
    /// effect system layers over the pulse: slow counter-rotating corona
    /// filaments licking outward from the ring, plus an occasional bright
    /// flare arc that erupts along the rim and dies away.  (This overlay is
    /// already suppressed entirely under Reduce Motion at the call site.)
    private var eclipsePitOverlay: some View {
        TimelineView(.animation(minimumInterval: cosmeticMotion.frameInterval(1.0 / 30.0), paused: cosmeticMotion.isPaused(reduceMotion: reduceMotion))) { tl in
            Canvas { ctx, size in
                let t: Double  = (heroTime ?? tl.date.timeIntervalSinceReferenceDate)
                let cx = size.width * 0.5, cy = size.height * 0.5
                let r  = min(size.width, size.height) * 0.32
                let pulse = 1.0 + 0.08 * sin(t * 1.6)

                ctx.fill(Path(CGRect(x: 0, y: 0, width: size.width, height: size.height)),
                         with: .color(Color(red: 0.02, green: 0.02, blue: 0.05)))
                let glowR = r * 2.4 * CGFloat(pulse)
                ctx.fill(Path(ellipseIn: CGRect(x: cx - glowR, y: cy - glowR, width: glowR * 2, height: glowR * 2)),
                    with: .radialGradient(Gradient(stops: [
                        .init(color: Color(red: 1.0, green: 0.82, blue: 0.38).opacity(0.0),  location: 0.45),
                        .init(color: Color(red: 1.0, green: 0.82, blue: 0.38).opacity(0.45), location: 0.60),
                        .init(color: Color(red: 1.0, green: 0.66, blue: 0.20).opacity(0.0),  location: 0.85),
                    ]),
                    center: CGPoint(x: cx, y: cy), startRadius: 0, endRadius: glowR))
                let ringR = r * 1.1

                // ── Corona filaments — thin plasma tongues rooted on the ring,
                // slowly rotating as a body, each flexing on its own beat.
                var fil = ctx
                fil.blendMode = .plusLighter
                let filaments = 12
                for i in 0..<filaments {
                    let base: Double = Double(i) / Double(filaments) * 2 * .pi
                    let a: Double = base + t * 0.20
                    // Each filament breathes: length swells and shrinks.
                    let flex: Double = 0.55 + 0.45 * sin(t * 1.1 + Double(i) * 2.1)
                    let len: CGFloat = r * (0.28 + 0.42 * CGFloat(flex))
                    let x0: CGFloat = cx + CGFloat(cos(a)) * ringR
                    let y0: CGFloat = cy + CGFloat(sin(a)) * ringR
                    let x1: CGFloat = cx + CGFloat(cos(a)) * (ringR + len)
                    let y1: CGFloat = cy + CGFloat(sin(a)) * (ringR + len)
                    var p = Path()
                    p.move(to: CGPoint(x: x0, y: y0))
                    p.addLine(to: CGPoint(x: x1, y: y1))
                    fil.stroke(p, with: .linearGradient(
                        Gradient(colors: [
                            Color(red: 1.0, green: 0.84, blue: 0.40).opacity(0.55 * flex),
                            Color(red: 1.0, green: 0.62, blue: 0.16).opacity(0.0),
                        ]),
                        startPoint: CGPoint(x: x0, y: y0),
                        endPoint:   CGPoint(x: x1, y: y1)),
                        style: StrokeStyle(lineWidth: max(1.0, r * 0.05), lineCap: .round))
                }

                // ── Occasional flare arc — every few seconds a bright arc
                // erupts along the rim, swells, and fades.  Eruption angle
                // hops per cycle so it never repeats in place.
                let flarePeriod: Double = 6.5
                let cycle: Double = (t / flarePeriod).rounded(.down)
                let prog: Double = (t - cycle * flarePeriod) / flarePeriod
                if prog < 0.22 {
                    let flare: Double = sin(prog / 0.22 * .pi)   // 0→1→0
                    let seed: Double = cycle * 2.399963           // golden-angle hop
                    let a0: Double = seed.truncatingRemainder(dividingBy: 2 * .pi)
                    let sweep: Double = 0.9 + 0.5 * flare
                    var arc = Path()
                    arc.addArc(center: CGPoint(x: cx, y: cy),
                               radius: ringR + r * 0.10 * CGFloat(flare),
                               startAngle: .radians(a0), endAngle: .radians(a0 + sweep),
                               clockwise: false)
                    fil.stroke(arc,
                               with: .color(Color(red: 1.0, green: 0.92, blue: 0.60).opacity(0.85 * flare)),
                               style: StrokeStyle(lineWidth: max(1.5, r * 0.07), lineCap: .round))
                }

                ctx.stroke(Path(ellipseIn: CGRect(x: cx - ringR, y: cy - ringR, width: ringR * 2, height: ringR * 2)),
                           with: .color(Color(red: 1.0, green: 0.86, blue: 0.42).opacity(0.9)),
                           lineWidth: max(1.5, r * 0.12))
                ctx.fill(Path(ellipseIn: CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2)),
                         with: .color(Color(red: 0.01, green: 0.01, blue: 0.03)))
            }
        }
    }

    /// Nightclub pit (Nightclub) — a sunken dance floor.  Standard audit: the
    /// old pit was big colored blobs twinkling three times a second with no
    /// sense of depth.  Now dark plum steps go down to a black middle, each
    /// step edged with a row of small warm bulbs (the same bulbs as the
    /// Marquee boundary) that breathe slowly, one step after the next.
    /// Drawn art (PitArt.drawNightclub): shows under Reduce Motion too,
    /// holding still.
    private var nightclubPitOverlay: some View {
        TimelineView(.animation(minimumInterval: cosmeticMotion.frameInterval(1.0 / 20.0),
                                paused: reduceMotion || cosmeticMotion.isPaused(reduceMotion: reduceMotion))) { tl in
            Canvas { ctx, size in
                let t: Double = heroTime ?? (reduceMotion ? 0.0 : tl.date.timeIntervalSinceReferenceDate)
                PitArt.drawNightclub(in: &ctx, size: size, t: t)
            }
        }
        .allowsHitTesting(false)
    }
}

// MARK: - Drawn pit art
//
// Pits whose names promise a look (Meadow grass, Graveyard stones, ruled
// Notebook paper …) draw it here instead of a flat color.  Standard pits are
// one still Canvas; the two Rare pits (Graveyard, Aurora) move gently.  Every
// design keeps a dark center so the hole still reads as a pit, and the
// caller's PitDepthShade darkens the rim and center on top.
extension PitOverlayView {

    /// Still art for the Standard drawn pits.
    var staticPitArt: some View {
        Canvas { ctx, size in
            PitArt.drawStatic(pit, in: &ctx, size: size)
        }
        .allowsHitTesting(false)
    }

    /// Graveyard (Rare): an open dirt grave with a headstone at the far end
    /// and thin smoke rising slowly out of it.
    var graveyardPitOverlay: some View {
        // Paused outright under Reduce Motion (even in play, where the motion
        // mode is `.live` and never pauses), frozen at t = 0.
        TimelineView(.animation(minimumInterval: cosmeticMotion.frameInterval(1.0 / 20.0),
                                paused: reduceMotion || cosmeticMotion.isPaused(reduceMotion: reduceMotion))) { tl in
            Canvas { ctx, size in
                let t: Double = heroTime ?? (reduceMotion ? 0.0 : tl.date.timeIntervalSinceReferenceDate)
                PitArt.drawGraveyard(in: &ctx, size: size, t: t)
            }
        }
        .allowsHitTesting(false)
    }

    /// Maelstrom (Storm set): layered storm cloud around a black center, with
    /// slow billows, rain, and a rare forked bolt.  Frozen (and flash-free)
    /// under Reduce Motion; a frozen tile shows one bolt.
    var maelstromPitOverlay: some View {
        TimelineView(.animation(minimumInterval: cosmeticMotion.frameInterval(1.0 / 20.0),
                                paused: reduceMotion || cosmeticMotion.isPaused(reduceMotion: reduceMotion))) { tl in
            Canvas { ctx, size in
                let t: Double = heroTime ?? (reduceMotion ? 0.0 : tl.date.timeIntervalSinceReferenceDate)
                let strike = StormArt.strike(t, seed: 0.17, frozen: heroTime != nil, still: reduceMotion)
                PitArt.drawMaelstrom(in: &ctx, size: size, t: t, strike: strike)
            }
        }
        .allowsHitTesting(false)
    }

    /// Aurora (Rare): the pit is full of northern lights — tall curtains of
    /// green, teal and violet swaying slowly over a dark depth.
    var auroraPitOverlay: some View {
        // Paused outright under Reduce Motion (even in play, where the motion
        // mode is `.live` and never pauses), frozen at t = 0.
        TimelineView(.animation(minimumInterval: cosmeticMotion.frameInterval(1.0 / 20.0),
                                paused: reduceMotion || cosmeticMotion.isPaused(reduceMotion: reduceMotion))) { tl in
            Canvas { ctx, size in
                let t: Double = heroTime ?? (reduceMotion ? 0.0 : tl.date.timeIntervalSinceReferenceDate)
                PitArt.drawAurora(in: &ctx, size: size, t: t)
            }
        }
        .allowsHitTesting(false)
    }
}

/// The drawing code behind the drawn pits.  Pure functions of the pit, its
/// size and (for the two Rare pits) the time, with fixed random seeds, so
/// every phone draws the same art.
enum PitArt {

    // MARK: Shared helpers

    private static func fill(_ ctx: inout GraphicsContext, _ size: CGSize, _ color: Color) {
        ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .color(color))
    }

    private static func line(_ ctx: inout GraphicsContext, _ a: CGPoint, _ b: CGPoint,
                             _ color: Color, _ width: CGFloat) {
        var p = Path()
        p.move(to: a)
        p.addLine(to: b)
        ctx.stroke(p, with: .color(color), lineWidth: width)
    }

    /// One closed outline through `points`.
    private static func polygon(_ points: [CGPoint]) -> Path {
        var p = Path()
        p.addLines(points)
        p.closeSubpath()
        return p
    }

    /// A rect inset by `d` on every side (never smaller than 1×1).
    private static func inset(_ size: CGSize, _ d: CGFloat) -> CGRect {
        let w: CGFloat = max(1, size.width - 2 * d)
        let h: CGFloat = max(1, size.height - 2 * d)
        return CGRect(x: (size.width - w) / 2, y: (size.height - h) / 2, width: w, height: h)
    }

    /// The outline of `rect` with each point pushed in or out by up to
    /// `jitter`, `step` points apart: a torn, burnt or rocky edge.
    private static func raggedRect(_ rect: CGRect, step: CGFloat, jitter: CGFloat,
                                   seed: UInt64) -> Path {
        var rng = SeededRNG(seed: seed)
        var pts: [CGPoint] = []
        let corners: [CGPoint] = [
            CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.minY),
            CGPoint(x: rect.maxX, y: rect.maxY), CGPoint(x: rect.minX, y: rect.maxY),
        ]
        for i in 0..<4 {
            let a = corners[i]
            let b = corners[(i + 1) % 4]
            let len: CGFloat = max(0.001, hypot(b.x - a.x, b.y - a.y))
            let n = max(2, Int(len / max(1, step)))
            let nx: CGFloat = -(b.y - a.y) / len
            let ny: CGFloat = (b.x - a.x) / len
            for k in 0..<n {
                let f: CGFloat = CGFloat(k) / CGFloat(n)
                let j: CGFloat = (CGFloat(rng.nextUnit()) - 0.5) * 2 * jitter
                pts.append(CGPoint(x: a.x + (b.x - a.x) * f + nx * j,
                                   y: a.y + (b.y - a.y) * f + ny * j))
            }
        }
        var p = Path()
        p.addLines(pts)
        p.closeSubpath()
        return p
    }

    /// Spots along every edge, each with its inward direction and the
    /// direction along the edge.
    private struct EdgeSpot {
        let point: CGPoint
        let inward: CGVector
        let along: CGVector
    }

    private static func edgeSpots(_ size: CGSize, spacing: CGFloat, seed: UInt64) -> [EdgeSpot] {
        var rng = SeededRNG(seed: seed)
        var out: [EdgeSpot] = []
        let w = size.width
        let h = size.height
        let edges: [(CGPoint, CGVector, CGVector, CGFloat)] = [
            (CGPoint(x: 0, y: 0), CGVector(dx: 0, dy: 1), CGVector(dx: 1, dy: 0), w),
            (CGPoint(x: 0, y: h), CGVector(dx: 0, dy: -1), CGVector(dx: 1, dy: 0), w),
            (CGPoint(x: 0, y: 0), CGVector(dx: 1, dy: 0), CGVector(dx: 0, dy: 1), h),
            (CGPoint(x: w, y: 0), CGVector(dx: -1, dy: 0), CGVector(dx: 0, dy: 1), h),
        ]
        for (origin, inward, along, len) in edges {
            let n = max(2, Int(len / max(1, spacing)))
            for k in 0..<n {
                let f: CGFloat = (CGFloat(k) + CGFloat(rng.nextUnit())) / CGFloat(n)
                let p = CGPoint(x: origin.x + along.dx * len * f, y: origin.y + along.dy * len * f)
                out.append(EdgeSpot(point: p, inward: inward, along: along))
            }
        }
        return out
    }

    // MARK: Standard pits (still)

    static func drawStatic(_ pit: Pit, in ctx: inout GraphicsContext, size: CGSize) {
        switch pit {
        case .meadow:    meadow(&ctx, size)
        case .ember:     ember(&ctx, size)
        case .notebook:  notebook(&ctx, size)
        case .graph:     blackout(&ctx, size)      // Neon set ("Blackout")
        case .blueprint:
            perspectiveGrid(&ctx, size, base: Color(red: 0.04, green: 0.11, blue: 0.27),
                            lineColor: Color(red: 0.92, green: 0.96, blue: 1.00), rings: 8, rays: 7)
            let m = min(size.width, size.height)
            ctx.stroke(Path(inset(size, m * 0.05)),
                       with: .color(Color.white.opacity(0.55)), lineWidth: 1)
        case .parchment: parchment(&ctx, size)
        case .sketch:    sketch(&ctx, size)
        case .origami:   origami(&ctx, size)
        case .velvet:    velvet(&ctx, size)
        case .sunset:    sunset(&ctx, size)
        case .mirage:    mirage(&ctx, size)
        case .tidePool:  tidePool(&ctx, size)
        case .vault:     vault(&ctx, size)
        case .canyon:    canyon(&ctx, size)
        case .downpour:  downpour(&ctx, size)
        case .syrup:     syrup(&ctx, size)
        case .sideline:  sideline(&ctx, size)
        case .pocket:    pocket(&ctx, size)
        case .crater:    crater(&ctx, size)
        case .deepEnd:   deepEnd(&ctx, size)
        case .twilight:  crevasse(&ctx, size)     // Quality round: Winter's Crevasse
        // — Standard audit: Bloom, Ocean —
        case .deepRose:  deepRose(&ctx, size)
        case .reef:      reef(&ctx, size)
        default:         break
        }
    }

    /// Crater (Fire set): a glowing orange-red rim stepping down to a dark core.
    private static func crater(_ ctx: inout GraphicsContext, _ size: CGSize) {
        let m = min(size.width, size.height)
        let layers: [Color] = [
            Color(red: 1.00, green: 0.56, blue: 0.16), Color(red: 0.90, green: 0.28, blue: 0.08),
            Color(red: 0.62, green: 0.12, blue: 0.04), Color(red: 0.34, green: 0.05, blue: 0.02),
            Color(red: 0.14, green: 0.02, blue: 0.01),
        ]
        let step: CGFloat = m * 0.07
        for (k, color) in layers.enumerated() {
            let r = inset(size, step * CGFloat(k))
            let layer: Path = k == 0
                ? Path(r)
                : raggedRect(r, step: max(3, m * 0.07), jitter: m * 0.012,
                             seed: 0xC2A7_0000 + UInt64(k))
            ctx.fill(layer, with: .color(color))
        }
    }

    /// Deep End (Water set): a pool that drops away.  A sunlit shelf at the
    /// rim steps down through five calm contours, turquoise to navy to
    /// near-black, with a white waterline round the edge and a soft glint
    /// on the first drop.  Still; the dark middle keeps it a hole at any size.
    private static func deepEnd(_ ctx: inout GraphicsContext, _ size: CGSize) {
        let m = min(size.width, size.height)
        let layers: [Color] = [
            Color(red: 0.62, green: 0.88, blue: 0.98), Color(red: 0.30, green: 0.66, blue: 0.94),
            Color(red: 0.12, green: 0.42, blue: 0.80), Color(red: 0.05, green: 0.22, blue: 0.56),
            Color(red: 0.02, green: 0.10, blue: 0.30), Color(red: 0.01, green: 0.03, blue: 0.12),
        ]
        let step: CGFloat = m * 0.062
        for (k, color) in layers.enumerated() {
            let r = inset(size, step * CGFloat(k))
            let layer: Path = k == 0
                ? Path(r)
                : Path(roundedRect: r, cornerRadius: m * CGFloat(0.06 + 0.03 * Double(k)))
            ctx.fill(layer, with: .color(color))
            if k > 0 {
                // A thin darker lip under each step reads as a drop, not a stripe.
                ctx.stroke(layer, with: .color(Color(red: 0.01, green: 0.06, blue: 0.22).opacity(0.28)),
                           lineWidth: max(0.6, m * 0.012))
            }
        }
        // Waterline along the rim, with a dark line just inside it: the
        // Shallows floor is light, so the edge of the hole needs a dark lip.
        ctx.stroke(Path(inset(size, 2.2)), with: .color(Color(red: 0.02, green: 0.14, blue: 0.40).opacity(0.55)),
                   lineWidth: 1.0)
        ctx.stroke(Path(inset(size, 0.8)), with: .color(Color.white.opacity(0.75)), lineWidth: 1.2)
        // Glint on the first drop, top-left.
        let g = inset(size, step)
        var glint = Path()
        glint.move(to: CGPoint(x: g.minX + g.width * 0.12, y: g.minY + m * 0.02))
        glint.addLine(to: CGPoint(x: g.minX + g.width * 0.46, y: g.minY + m * 0.02))
        ctx.stroke(glint, with: .color(Color.white.opacity(0.55)),
                   style: StrokeStyle(lineWidth: max(0.8, m * 0.018), lineCap: .round))
    }

    /// Blackout (Neon set, id `graph`): a pitch-black hole inside a bright
    /// neon tube.  The old perspective grid turned to noise on small pits and
    /// looked like the Grid City floor; this reads at any size — a glowing
    /// cyan rim, a thinner magenta step below it, then nothing but black.
    private static func blackout(_ ctx: inout GraphicsContext, _ size: CGSize) {
        fill(&ctx, size, Color(red: 0.02, green: 0.02, blue: 0.045))
        let m = min(size.width, size.height)
        let cyan = Color(red: 0.20, green: 0.95, blue: 1.00)
        let magenta = Color(red: 1.00, green: 0.30, blue: 0.85)
        let tube: CGFloat = max(1.4, m * 0.07)
        let rimRect = inset(size, tube * 0.9)
        let rim = Path(roundedRect: rimRect, cornerRadius: m * 0.06)
        ctx.stroke(rim, with: .color(cyan.opacity(0.30)), lineWidth: tube * 2.4)      // glow
        ctx.stroke(rim, with: .color(cyan.opacity(0.95)), lineWidth: tube)
        ctx.stroke(rim, with: .color(Color.white.opacity(0.75)), lineWidth: max(0.5, tube * 0.28))
        // One step down: a dimmer magenta tube, so the hole has depth.
        let stepRect = inset(size, tube * 0.9 + m * 0.13)
        if stepRect.width > tube * 2, stepRect.height > tube * 2 {
            let step = Path(roundedRect: stepRect, cornerRadius: m * 0.04)
            ctx.stroke(step, with: .color(magenta.opacity(0.20)), lineWidth: tube * 1.6)
            ctx.stroke(step, with: .color(magenta.opacity(0.60)), lineWidth: max(0.8, tube * 0.55))
        }
        // A second step down: a faint deep-violet tube, almost lost in the dark.
        let deepRect = inset(size, tube * 0.9 + m * 0.21)
        if deepRect.width > tube * 2, deepRect.height > tube * 2 {
            let deep = Path(roundedRect: deepRect, cornerRadius: m * 0.035)
            ctx.stroke(deep, with: .color(Color(red: 0.42, green: 0.20, blue: 0.95).opacity(0.34)),
                       lineWidth: max(0.7, tube * 0.40))
        }
        // The pit itself: solid black from there in.
        let core = inset(size, tube * 0.9 + m * 0.27)
        if core.width > 0, core.height > 0 {
            ctx.fill(Path(roundedRect: core, cornerRadius: m * 0.03),
                     with: .color(Color(red: 0.0, green: 0.0, blue: 0.02)))
        }
    }

    /// Maelstrom (Storm set): storm cloud stepping down in ragged layers to a
    /// black center (the Crater pit's layered depth, in storm grays), a few
    /// billows drifting slowly around the rim, rain falling in, and rarely a
    /// forked bolt that lights the cloud walls.  `strike` carries the flash
    /// (level 0 = none).
    static func drawMaelstrom(in ctx: inout GraphicsContext, size: CGSize, t: Double,
                              strike: (level: Double, id: UInt64)) {
        let m = min(size.width, size.height)
        // The rim is the brightest step and clearly lighter than the dark
        // Overcast floor, so the hole's edge reads at any size.
        let layers: [Color] = [
            Color(red: 0.66, green: 0.68, blue: 0.74), Color(red: 0.42, green: 0.44, blue: 0.50),
            Color(red: 0.25, green: 0.26, blue: 0.32), Color(red: 0.13, green: 0.13, blue: 0.17),
            Color(red: 0.03, green: 0.03, blue: 0.05),
        ]
        let step: CGFloat = m * 0.075
        for (k, color) in layers.enumerated() {
            let r = inset(size, step * CGFloat(k))
            guard r.width > 0, r.height > 0 else { break }
            let layer: Path = k == 0
                ? Path(r)
                : raggedRect(r, step: max(3, m * 0.07), jitter: m * 0.014,
                             seed: 0x3AE1_0000 + UInt64(k))
            ctx.fill(layer, with: .color(color))
        }
        let whole = CGRect(origin: .zero, size: size)
        // Slow billows over the outer cloud wall.
        StormArt.clouds(ctx, in: whole, t: t, seed: 0x3AE1_C10D, count: 5, blob: m * 0.30,
                        speed: Double(m) * 0.03, lightAlpha: 0.16, darkAlpha: 0.20)
        // Rain driving into the hole.
        let drops: Int = min(14, max(3, Int(size.width * size.height / 700)))
        StormArt.rain(ctx, in: whole, t: t, seed: 0x3AE1_7A1D, count: drops, length: max(3, m * 0.16),
                      alpha: 0.24, speed: Double(m) * 0.55, width: max(0.6, m * 0.018))
        // A pale edge line marks the lip of the hole.
        ctx.stroke(Path(inset(size, 0.8)), with: .color(Color(red: 0.86, green: 0.88, blue: 0.94).opacity(0.70)),
                   lineWidth: 1.2)
        if strike.level > 0.02 {
            ctx.fill(Path(whole), with: .color(StormArt.glow.opacity(0.20 * strike.level)))
            var rng = SeededRNG(seed: strike.id &* 7919 &+ 23)
            let fromLeft: Bool = rng.nextUnit() < 0.5
            let a = CGPoint(x: fromLeft ? size.width * 0.06 : size.width * 0.94,
                            y: size.height * CGFloat(0.05 + 0.25 * rng.nextUnit()))
            let b = CGPoint(x: size.width * CGFloat(0.40 + 0.20 * rng.nextUnit()),
                            y: size.height * CGFloat(0.50 + 0.15 * rng.nextUnit()))
            StormArt.drawBolt(ctx, from: a, to: b, seed: strike.id, level: strike.level,
                              width: max(0.8, m * 0.028))
        }
        // The eye of the hole stays black, whatever the weather above it.
        let core = inset(size, m * 0.34)
        if core.width > 0, core.height > 0 {
            ctx.fill(Path(roundedRect: core, cornerRadius: m * 0.08),
                     with: .color(Color(red: 0.01, green: 0.01, blue: 0.02).opacity(0.90)))
        }
    }

    /// Meadow: long, dense grass blades leaning in over the rim.
    private static func meadow(_ ctx: inout GraphicsContext, _ size: CGSize) {
        fill(&ctx, size, Color(red: 0.04, green: 0.13, blue: 0.05))
        let m = min(size.width, size.height)
        // Two passes: long dark blades behind, shorter bright ones in front.
        for pass in 0..<2 {
            var rng = SeededRNG(seed: pass == 0 ? 0x3EAD_0001 : 0x3EAD_0002)
            let spots = edgeSpots(size, spacing: pass == 0 ? 3.2 : 4.2,
                                  seed: pass == 0 ? 0x3EAD_1001 : 0x3EAD_1002)
            for s in spots {
                let r = CGFloat(rng.nextUnit())
                let len: CGFloat = m * (pass == 0 ? 0.24 + 0.16 * r : 0.13 + 0.10 * r)
                let lean: CGFloat = (CGFloat(rng.nextUnit()) - 0.5) * len * 0.9
                let bw: CGFloat = pass == 0 ? 2.4 : 2.0
                let tip = CGPoint(x: s.point.x + s.inward.dx * len + s.along.dx * lean,
                                  y: s.point.y + s.inward.dy * len + s.along.dy * lean)
                let left = CGPoint(x: s.point.x - s.along.dx * bw, y: s.point.y - s.along.dy * bw)
                let right = CGPoint(x: s.point.x + s.along.dx * bw, y: s.point.y + s.along.dy * bw)
                let c1 = CGPoint(x: s.point.x + s.inward.dx * len * 0.6,
                                 y: s.point.y + s.inward.dy * len * 0.6)
                let c2 = CGPoint(x: right.x + s.inward.dx * len * 0.5,
                                 y: right.y + s.inward.dy * len * 0.5)
                var blade = Path()
                blade.move(to: left)
                blade.addQuadCurve(to: tip, control: c1)
                blade.addQuadCurve(to: right, control: c2)
                blade.closeSubpath()
                let g = Double(rng.nextUnit())
                let back: Color = Color(red: 0.10 + 0.06 * g, green: 0.30 + 0.12 * g, blue: 0.08 + 0.04 * g)
                let front: Color = Color(red: 0.22 + 0.10 * g, green: 0.52 + 0.16 * g, blue: 0.14 + 0.06 * g)
                let color: Color = pass == 0 ? back : front
                ctx.fill(blade, with: .color(color))
            }
        }
    }

    /// Ember: dim glowing coals at the bottom, ash-gray rim.
    private static func ember(_ ctx: inout GraphicsContext, _ size: CGSize) {
        fill(&ctx, size, Color(red: 0.09, green: 0.03, blue: 0.025))
        let w = size.width
        let h = size.height
        let m = min(w, h)
        var rng = SeededRNG(seed: 0xE3BE_0001)
        let count = max(8, min(30, Int(w * h / (m * m) * 12)))
        for _ in 0..<count {
            let a = rng.nextUnit() * 2 * .pi
            let d = sqrt(rng.nextUnit())
            let cx: CGFloat = w / 2 + CGFloat(cos(a) * d) * w * 0.30
            let cy: CGFloat = h / 2 + CGFloat(sin(a) * d) * h * 0.30
            let r: CGFloat = m * (0.035 + 0.04 * CGFloat(rng.nextUnit()))
            let heat = 0.55 + 0.45 * rng.nextUnit()
            let center = CGPoint(x: cx, y: cy)
            ctx.fill(Path(ellipseIn: CGRect(x: cx - r * 1.8, y: cy - r * 1.8, width: r * 3.6, height: r * 3.6)),
                     with: .radialGradient(Gradient(colors: [
                        Color(red: 1.0, green: 0.45, blue: 0.10).opacity(0.35 * heat), .clear]),
                        center: center, startRadius: 0, endRadius: r * 1.8))
            ctx.fill(Path(ellipseIn: CGRect(x: cx - r, y: cy - r * 0.8, width: r * 2, height: r * 1.6)),
                     with: .radialGradient(Gradient(colors: [
                        Color(red: 1.0, green: 0.62, blue: 0.22).opacity(heat),
                        Color(red: 0.55, green: 0.10, blue: 0.03).opacity(0.9)]),
                        center: center, startRadius: 0, endRadius: r))
        }
        // Ash rim with a few pale specks.
        ctx.stroke(Path(inset(size, m * 0.06)),
                   with: .color(Color(white: 0.40).opacity(0.65)), lineWidth: m * 0.12)
        for s in edgeSpots(size, spacing: 7, seed: 0xE3BE_0002) {
            let d: CGFloat = m * 0.12 * CGFloat(rng.nextUnit())
            let p = CGPoint(x: s.point.x + s.inward.dx * d, y: s.point.y + s.inward.dy * d)
            ctx.fill(Path(ellipseIn: CGRect(x: p.x - 0.8, y: p.y - 0.8, width: 1.6, height: 1.6)),
                     with: .color(Color(white: 0.72).opacity(0.6)))
        }
    }

    /// Notebook: a torn-paper edge with blue ruled lines and a red margin.
    private static func notebook(_ ctx: inout GraphicsContext, _ size: CGSize) {
        let w = size.width
        let h = size.height
        let m = min(w, h)
        fill(&ctx, size, Color(red: 0.93, green: 0.91, blue: 0.84))
        let gap: CGFloat = max(4, m * 0.09)
        var y: CGFloat = gap * 0.7
        while y < h {
            line(&ctx, CGPoint(x: 0, y: y), CGPoint(x: w, y: y),
                 Color(red: 0.45, green: 0.62, blue: 0.90).opacity(0.75), 0.8)
            y += gap
        }
        line(&ctx, CGPoint(x: w * 0.12, y: 0), CGPoint(x: w * 0.12, y: h),
             Color(red: 0.85, green: 0.25, blue: 0.25).opacity(0.7), 0.9)
        let hole = raggedRect(inset(size, m * 0.16), step: max(2.5, m * 0.05),
                              jitter: m * 0.035, seed: 0x0B00_0001)
        ctx.fill(hole, with: .color(Color(red: 0.11, green: 0.08, blue: 0.05)))
        ctx.stroke(hole, with: .color(Color.black.opacity(0.35)), lineWidth: 1.2)
    }

    /// Graph and Blueprint: grid lines shrinking toward the center, like a
    /// grid drawn down the inside of a deep shaft.
    private static func perspectiveGrid(_ ctx: inout GraphicsContext, _ size: CGSize,
                                        base: Color, lineColor: Color,
                                        rings: Int, rays: Int) {
        fill(&ctx, size, base)
        let w = size.width
        let h = size.height
        let c = CGPoint(x: w / 2, y: h / 2)
        let innermost: CGFloat = pow(0.74, CGFloat(rings))
        // Rays from the rim toward the center, stopping at the innermost ring.
        for i in 0...rays {
            let f: CGFloat = CGFloat(i) / CGFloat(rays)
            let rim: [CGPoint] = [CGPoint(x: w * f, y: 0), CGPoint(x: w * f, y: h),
                                  CGPoint(x: 0, y: h * f), CGPoint(x: w, y: h * f)]
            for p in rim {
                let q = CGPoint(x: c.x + (p.x - c.x) * innermost, y: c.y + (p.y - c.y) * innermost)
                line(&ctx, p, q, lineColor.opacity(0.35), 0.7)
            }
        }
        for k in 1...rings {
            let f: CGFloat = pow(0.74, CGFloat(k))
            let r = CGRect(x: c.x - w * f / 2, y: c.y - h * f / 2, width: w * f, height: h * f)
            let a: Double = 0.15 + 0.55 * Double(f)
            ctx.stroke(Path(r), with: .color(lineColor.opacity(a)), lineWidth: 0.8)
        }
    }

    /// Parchment: a burnt, curled parchment edge around the hole.
    private static func parchment(_ ctx: inout GraphicsContext, _ size: CGSize) {
        let m = min(size.width, size.height)
        fill(&ctx, size, Color(red: 0.80, green: 0.69, blue: 0.48))
        // Age stains in the corners.
        let corners: [CGPoint] = [.zero, CGPoint(x: size.width, y: 0),
                                  CGPoint(x: 0, y: size.height),
                                  CGPoint(x: size.width, y: size.height)]
        for (i, corner) in corners.enumerated() {
            let r: CGFloat = m * (0.30 + 0.06 * CGFloat(i % 2))
            ctx.fill(Path(ellipseIn: CGRect(x: corner.x - r, y: corner.y - r, width: r * 2, height: r * 2)),
                     with: .radialGradient(Gradient(colors: [
                        Color(red: 0.45, green: 0.30, blue: 0.14).opacity(0.55), .clear]),
                        center: corner, startRadius: 0, endRadius: r))
        }
        let hole = raggedRect(inset(size, m * 0.17), step: max(3, m * 0.07),
                              jitter: m * 0.05, seed: 0x9A5C_0001)
        // Scorch: a wide dark-brown char, then a thin orange ember line.
        ctx.stroke(hole, with: .color(Color(red: 0.25, green: 0.12, blue: 0.04).opacity(0.85)),
                   lineWidth: m * 0.08)
        ctx.stroke(hole, with: .color(Color(red: 0.80, green: 0.38, blue: 0.08).opacity(0.45)),
                   lineWidth: max(0.8, m * 0.02))
        ctx.fill(hole, with: .color(Color(red: 0.10, green: 0.06, blue: 0.03)))
    }

    /// Sketch: pencil cross-hatching that gets denser toward the center.
    private static func sketch(_ ctx: inout GraphicsContext, _ size: CGSize) {
        fill(&ctx, size, Color(red: 0.34, green: 0.34, blue: 0.36))
        let m = min(size.width, size.height)
        let spacing: CGFloat = max(2.6, m * 0.065)
        let span: CGFloat = size.width + size.height
        let pencil = Color(red: 0.06, green: 0.06, blue: 0.08).opacity(0.55)
        for layer in 0..<4 {
            let r = inset(size, m * 0.09 * CGFloat(layer))
            let rising = layer % 2 == 0
            ctx.drawLayer { l in
                l.clip(to: Path(r))
                var x: CGFloat = -span
                while x < span {
                    var p = Path()
                    if rising {
                        p.move(to: CGPoint(x: x, y: 0))
                        p.addLine(to: CGPoint(x: x + size.height, y: size.height))
                    } else {
                        p.move(to: CGPoint(x: x + size.height, y: 0))
                        p.addLine(to: CGPoint(x: x, y: size.height))
                    }
                    l.stroke(p, with: .color(pencil), lineWidth: 0.7)
                    x += spacing
                }
            }
        }
    }

    /// Origami: folded-paper creases stepping down into a funnel.
    private static func origami(_ ctx: inout GraphicsContext, _ size: CGSize) {
        let m = min(size.width, size.height)
        let steps = 5
        let step: CGFloat = m * 0.085
        let shade: [Double] = [1.0, 0.82, 0.62, 0.48]   // top, left, right, bottom
        for k in 0..<steps {
            let outer = inset(size, step * CGFloat(k))
            let inner = inset(size, step * CGFloat(k + 1))
            let tone: Double = 0.58 * pow(0.70, Double(k))
            let faces: [[CGPoint]] = [
                [CGPoint(x: outer.minX, y: outer.minY), CGPoint(x: outer.maxX, y: outer.minY),
                 CGPoint(x: inner.maxX, y: inner.minY), CGPoint(x: inner.minX, y: inner.minY)],
                [CGPoint(x: outer.minX, y: outer.minY), CGPoint(x: inner.minX, y: inner.minY),
                 CGPoint(x: inner.minX, y: inner.maxY), CGPoint(x: outer.minX, y: outer.maxY)],
                [CGPoint(x: outer.maxX, y: outer.minY), CGPoint(x: outer.maxX, y: outer.maxY),
                 CGPoint(x: inner.maxX, y: inner.maxY), CGPoint(x: inner.maxX, y: inner.minY)],
                [CGPoint(x: outer.minX, y: outer.maxY), CGPoint(x: inner.minX, y: inner.maxY),
                 CGPoint(x: inner.maxX, y: inner.maxY), CGPoint(x: outer.maxX, y: outer.maxY)],
            ]
            for (i, face) in faces.enumerated() {
                var p = Path()
                p.addLines(face)
                p.closeSubpath()
                let v: Double = tone * shade[i]
                ctx.fill(p, with: .color(Color(red: v * 1.05, green: v * 0.97, blue: v * 0.86)))
            }
        }
        ctx.fill(Path(inset(size, step * CGFloat(steps))),
                 with: .color(Color(red: 0.06, green: 0.05, blue: 0.04)))
        // Diagonal creases from the corners down to the center.
        let c = CGPoint(x: size.width / 2, y: size.height / 2)
        let corners: [CGPoint] = [.zero, CGPoint(x: size.width, y: 0),
                                  CGPoint(x: 0, y: size.height),
                                  CGPoint(x: size.width, y: size.height)]
        for corner in corners {
            line(&ctx, corner, c, Color.black.opacity(0.25), 0.8)
        }
    }

    /// Velvet: soft sheen on the inner wall.
    private static func velvet(_ ctx: inout GraphicsContext, _ size: CGSize) {
        let w = size.width
        let h = size.height
        let m = min(w, h)
        fill(&ctx, size, Color(red: 0.08, green: 0.02, blue: 0.12))
        ctx.fill(Path(CGRect(x: 0, y: 0, width: w, height: m * 0.32)),
                 with: .linearGradient(Gradient(colors: [
                    Color(red: 0.62, green: 0.32, blue: 0.72).opacity(0.38), .clear]),
                    startPoint: .zero, endPoint: CGPoint(x: 0, y: m * 0.32)))
        ctx.fill(Path(CGRect(origin: .zero, size: size)),
                 with: .radialGradient(Gradient(colors: [
                    Color(red: 0.55, green: 0.24, blue: 0.66).opacity(0.32), .clear]),
                    center: CGPoint(x: w * 0.30, y: h * 0.26), startRadius: 0, endRadius: m * 0.55))
        let sideX: CGFloat = w - m * 0.22
        ctx.fill(Path(CGRect(x: sideX, y: 0, width: m * 0.22, height: h)),
                 with: .linearGradient(Gradient(colors: [.clear,
                    Color(red: 0.40, green: 0.15, blue: 0.50).opacity(0.22)]),
                    startPoint: CGPoint(x: sideX, y: 0), endPoint: CGPoint(x: w, y: 0)))
    }

    /// Sunset: deep red at the rim falling to purple at the center.
    private static func sunset(_ ctx: inout GraphicsContext, _ size: CGSize) {
        let c = CGPoint(x: size.width / 2, y: size.height / 2)
        let stops: [Gradient.Stop] = [
            .init(color: Color(red: 0.12, green: 0.03, blue: 0.17), location: 0.0),
            .init(color: Color(red: 0.30, green: 0.05, blue: 0.20), location: 0.45),
            .init(color: Color(red: 0.50, green: 0.10, blue: 0.06), location: 0.80),
            .init(color: Color(red: 0.62, green: 0.20, blue: 0.06), location: 1.0),
        ]
        ctx.fill(Path(CGRect(origin: .zero, size: size)),
                 with: .radialGradient(Gradient(stops: stops), center: c, startRadius: 0,
                                       endRadius: max(size.width, size.height) * 0.62))
    }

    /// Tide Pool (Citrus set): a wet-sand rim, a line of foam, then turquoise
    /// shallows stepping down through teal to a dark deep center.  Static.
    private static func tidePool(_ ctx: inout GraphicsContext, _ size: CGSize) {
        let m = min(size.width, size.height)
        let layers: [Color] = [
            Color(red: 0.70, green: 0.60, blue: 0.42),   // wet sand rim
            Color(red: 0.22, green: 0.72, blue: 0.70),   // turquoise shallows
            Color(red: 0.08, green: 0.48, blue: 0.52),   // teal
            Color(red: 0.03, green: 0.26, blue: 0.32),   // deep
            Color(red: 0.01, green: 0.09, blue: 0.13),   // dark center
        ]
        let step: CGFloat = m * 0.075
        for (k, color) in layers.enumerated() {
            let r = inset(size, step * CGFloat(k))
            let layer: Path = k == 0
                ? Path(r)
                : raggedRect(r, step: max(3, m * 0.08), jitter: m * 0.014,
                             seed: 0x71DE_0000 + UInt64(k))
            ctx.fill(layer, with: .color(color))
            if k == 1 {
                // Foam where the water meets the sand.
                ctx.stroke(layer, with: .color(Color.white.opacity(0.70)), lineWidth: max(1, m * 0.02))
            }
        }
        // Two soft light ripples on the shallows; a pale pebble on the sand.
        let rip = inset(size, step * 1.55)
        ctx.stroke(Path(roundedRect: rip, cornerRadius: m * 0.14),
                   with: .color(Color.white.opacity(0.22)), lineWidth: 0.8)
        if m >= 30 {
            let pr: CGFloat = max(1.2, m * 0.028)
            let pc = CGPoint(x: size.width - step * 0.5, y: step * 0.55)
            ctx.fill(Path(ellipseIn: CGRect(x: pc.x - pr, y: pc.y - pr * 0.8, width: pr * 2, height: pr * 1.6)),
                     with: .color(Color(red: 0.96, green: 0.92, blue: 0.82).opacity(0.9)))
        }
    }

    // — Quality-standard audit: Citrus —
    /// Tide Pool with its tide (R6: water should move).  Draws the still pool,
    /// then lets the foam line breathe on a 7-second period and sends one
    /// faint ripple ring slowly inward over the shallows every 9 seconds.
    /// `t` = 0 gives exactly the still pool.
    static func drawTidePool(in ctx: inout GraphicsContext, size: CGSize, t: Double) {
        tidePool(&ctx, size)
        guard t > 0 else { return }
        let m = min(size.width, size.height)
        let step: CGFloat = m * 0.075
        // Foam breathing where the water meets the sand.
        let breathe: Double = 0.5 + 0.5 * sin(t * 0.9)
        let foamRect = inset(size, step * CGFloat(1.0 + 0.10 * breathe))
        guard foamRect.width > 0, foamRect.height > 0 else { return }
        let foam = raggedRect(foamRect, step: max(3, m * 0.08), jitter: m * 0.014, seed: 0x71DE_0001)
        ctx.stroke(foam, with: .color(Color.white.opacity(0.10 + 0.18 * breathe)), lineWidth: max(0.8, m * 0.016))
        // One ripple ring travelling inward, fading as it goes.
        let u: Double = (t / 9.0).truncatingRemainder(dividingBy: 1.0)
        let rr = inset(size, step * CGFloat(1.3 + 1.2 * u))
        if rr.width > 0, rr.height > 0 {
            ctx.stroke(Path(roundedRect: rr, cornerRadius: m * 0.14),
                       with: .color(Color.white.opacity(0.20 * sin(u * .pi))), lineWidth: 0.8)
        }
    }

    /// Vault (Midas set): a treasury shaft.  Square gold steps descend from a
    /// bright rim, each with a lit edge and a shadowed edge, to a dark floor
    /// where a few coins glint.  Static.
    private static func vault(_ ctx: inout GraphicsContext, _ size: CGSize) {
        let m = min(size.width, size.height)
        let steps: [Color] = [
            Color(red: 0.98, green: 0.82, blue: 0.36),
            Color(red: 0.80, green: 0.60, blue: 0.20),
            Color(red: 0.56, green: 0.39, blue: 0.11),
            Color(red: 0.32, green: 0.21, blue: 0.06),
            Color(red: 0.07, green: 0.05, blue: 0.02),
        ]
        let d: CGFloat = m * 0.075
        for (k, color) in steps.enumerated() {
            let r = inset(size, d * CGFloat(k))
            ctx.fill(Path(r), with: .color(color))
            guard k < steps.count - 1 else { continue }
            // Lit top and left edges, shadowed bottom and right edges.
            var lit = Path()
            lit.move(to: CGPoint(x: r.minX, y: r.maxY))
            lit.addLine(to: CGPoint(x: r.minX, y: r.minY))
            lit.addLine(to: CGPoint(x: r.maxX, y: r.minY))
            ctx.stroke(lit, with: .color(Color.white.opacity(0.30)), lineWidth: 0.8)
            var shade = Path()
            shade.move(to: CGPoint(x: r.maxX, y: r.minY))
            shade.addLine(to: CGPoint(x: r.maxX, y: r.maxY))
            shade.addLine(to: CGPoint(x: r.minX, y: r.maxY))
            ctx.stroke(shade, with: .color(Color.black.opacity(0.28)), lineWidth: 0.8)
        }
        // Coins on the vault floor: small, dim, so the center stays dark.
        let core = inset(size, d * CGFloat(steps.count - 1))
        var rng = SeededRNG(seed: 0x60_1D_BA_45)
        let coins = m >= 30 ? 5 : 2
        for _ in 0..<coins {
            let cr: CGFloat = max(1.0, m * 0.022)
            let x: CGFloat = core.minX + cr + CGFloat(rng.nextUnit()) * max(1, core.width - cr * 2)
            let y: CGFloat = core.minY + cr + CGFloat(rng.nextUnit()) * max(1, core.height - cr * 2)
            ctx.fill(Path(ellipseIn: CGRect(x: x - cr, y: y - cr * 0.7, width: cr * 2, height: cr * 1.4)),
                     with: .color(Color(red: 1.0, green: 0.84, blue: 0.36).opacity(0.55)))
        }
    }

    /// Mirage: faint wavy heat-haze rings inside.
    private static func mirage(_ ctx: inout GraphicsContext, _ size: CGSize) {
        let w = size.width
        let h = size.height
        fill(&ctx, size, Color(red: 0.20, green: 0.13, blue: 0.05))
        let c = CGPoint(x: w / 2, y: h / 2)
        let n = 56
        for k in 1...6 {
            let f: CGFloat = 1 - CGFloat(k) * 0.14
            var p = Path()
            for i in 0...n {
                let a: Double = Double(i) / Double(n) * 2 * .pi
                let wob: CGFloat = 1 + 0.04 * CGFloat(sin(a * 7 + Double(k) * 1.3))
                let pt = CGPoint(x: c.x + CGFloat(cos(a)) * w / 2 * f * wob,
                                 y: c.y + CGFloat(sin(a)) * h / 2 * f * wob)
                if i == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
            }
            p.closeSubpath()
            let a: Double = 0.10 + 0.03 * Double(7 - k)
            ctx.stroke(p, with: .color(Color(red: 0.90, green: 0.74, blue: 0.48).opacity(a)), lineWidth: 1.0)
        }
    }

    /// Canyon: layered rock strata stepping down.
    private static func canyon(_ ctx: inout GraphicsContext, _ size: CGSize) {
        let m = min(size.width, size.height)
        let strata: [Color] = [
            Color(red: 0.62, green: 0.32, blue: 0.17), Color(red: 0.50, green: 0.23, blue: 0.12),
            Color(red: 0.66, green: 0.40, blue: 0.22), Color(red: 0.40, green: 0.17, blue: 0.09),
            Color(red: 0.30, green: 0.12, blue: 0.07), Color(red: 0.17, green: 0.07, blue: 0.04),
        ]
        let step: CGFloat = m * 0.075
        for (k, color) in strata.enumerated() {
            let r = inset(size, step * CGFloat(k))
            let layer: Path = k == 0
                ? Path(r)
                : raggedRect(r, step: max(3, m * 0.06), jitter: m * 0.015,
                             seed: 0xCA27_0000 + UInt64(k))
            ctx.fill(layer, with: .color(color))
            if k > 0 { ctx.stroke(layer, with: .color(Color.black.opacity(0.28)), lineWidth: 1) }
        }
    }

    /// Downpour: rain streaks falling in toward the dark center.
    private static func downpour(_ ctx: inout GraphicsContext, _ size: CGSize) {
        let w = size.width
        let h = size.height
        let m = min(w, h)
        fill(&ctx, size, Color(red: 0.07, green: 0.11, blue: 0.19))
        var rng = SeededRNG(seed: 0xD0E9_0001)
        let c = CGPoint(x: w / 2, y: h / 2)
        let half: CGFloat = max(w, h) * 0.5
        let count = max(24, min(90, Int(w * h / (m * m) * 40)))
        for _ in 0..<count {
            let p = CGPoint(x: CGFloat(rng.nextUnit()) * w, y: CGFloat(rng.nextUnit()) * h)
            let dx: CGFloat = c.x - p.x
            let dy: CGFloat = c.y - p.y
            let dist: CGFloat = max(0.001, hypot(dx, dy))
            let rim: CGFloat = min(1, dist / half)          // 0 at the center, 1 at the rim
            let len: CGFloat = m * (0.05 + 0.12 * CGFloat(rng.nextUnit())) * (0.4 + 0.6 * rim)
            let q = CGPoint(x: p.x + dx / dist * len, y: p.y + dy / dist * len)
            let a: Double = 0.12 + 0.30 * Double(rim)
            line(&ctx, p, q, Color(red: 0.62, green: 0.76, blue: 0.96).opacity(a), 0.8)
        }
    }

    /// Syrup (Candyland): a pit of poured sweets.  Standard audit: the old
    /// pit was one gradient with drips on the top edge only.  Now it steps
    /// down like a cut cake: pink frosting at the rim (brightest), then
    /// caramel, toffee, dark chocolate and a near-black middle, with frosting
    /// dripping inward all the way round and a small gloss on each drip.
    /// Still.
    private static func syrup(_ ctx: inout GraphicsContext, _ size: CGSize) {
        let m: CGFloat = min(size.width, size.height)
        let layers: [Color] = [
            Color(red: 0.99, green: 0.74, blue: 0.84), Color(red: 0.86, green: 0.56, blue: 0.22),
            Color(red: 0.60, green: 0.32, blue: 0.10), Color(red: 0.34, green: 0.15, blue: 0.07),
            Color(red: 0.16, green: 0.06, blue: 0.04), Color(red: 0.05, green: 0.015, blue: 0.02),
        ]
        let step: CGFloat = m * 0.066
        for (k, color) in layers.enumerated() {
            let r: CGRect = inset(size, step * CGFloat(k))
            let layer: Path = k == 0 ? Path(r) : Path(roundedRect: r, cornerRadius: m * CGFloat(0.05 + 0.03 * Double(k)))
            ctx.fill(layer, with: .color(color))
            if k > 0 {
                // A dark lip under each step so it reads as a drop.
                ctx.stroke(layer, with: .color(Color(red: 0.10, green: 0.03, blue: 0.02).opacity(0.30)),
                           lineWidth: max(0.6, m * 0.012))
            }
        }
        // Frosting drips running in from the rim.
        let frosting: Color = layers[0]
        var rng = SeededRNG(seed: 0x5E2F_0002)
        for spot in edgeSpots(size, spacing: max(8, m * 0.20), seed: 0x5E2F_0001) {
            let len: CGFloat = m * CGFloat(0.07 + 0.10 * rng.nextUnit())
            let dw: CGFloat = m * CGFloat(0.045 + 0.025 * rng.nextUnit())
            let tip = CGPoint(x: spot.point.x + spot.inward.dx * len, y: spot.point.y + spot.inward.dy * len)
            var drip = Path()
            drip.move(to: spot.point)
            drip.addLine(to: tip)
            ctx.stroke(drip.offsetBy(dx: 0, dy: m * 0.008),
                       with: .color(Color(red: 0.30, green: 0.10, blue: 0.08).opacity(0.30)),
                       style: StrokeStyle(lineWidth: dw, lineCap: .round))
            ctx.stroke(drip, with: .color(frosting), style: StrokeStyle(lineWidth: dw, lineCap: .round))
            let g: CGFloat = dw * 0.26
            ctx.fill(Path(ellipseIn: CGRect(x: tip.x - dw * 0.18 - g / 2, y: tip.y - dw * 0.18 - g / 2, width: g, height: g)),
                     with: .color(Color.white.opacity(0.80)))
        }
        // The frosted rim itself, with a white line where the light catches it.
        ctx.stroke(Path(inset(size, m * 0.012)), with: .color(frosting), lineWidth: m * 0.03)
        ctx.stroke(Path(inset(size, 0.7)), with: .color(Color.white.opacity(0.70)), lineWidth: 1)
    }

    /// A rectangle whose edge is a ring of round petal lobes: the rounded
    /// rectangle plus circles centered along its edge.
    private static func petalRing(_ rect: CGRect, lobe: CGFloat, corner: CGFloat, offsetHalf: Bool) -> Path {
        var p = Path(roundedRect: rect, cornerRadius: corner)
        guard rect.width > lobe * 2, rect.height > lobe * 2 else { return p }
        let nx: Int = max(2, Int(rect.width / (lobe * 1.7)))
        let ny: Int = max(2, Int(rect.height / (lobe * 1.7)))
        let shift: CGFloat = offsetHalf ? 0.5 : 0.0
        for i in 0..<nx {
            let x: CGFloat = rect.minX + rect.width * (CGFloat(i) + 0.5 + shift * 0.6) / CGFloat(nx)
            guard x < rect.maxX - lobe * 0.3 else { continue }
            p.addEllipse(in: CGRect(x: x - lobe, y: rect.minY - lobe * 0.45, width: lobe * 2, height: lobe * 2))
            p.addEllipse(in: CGRect(x: x - lobe, y: rect.maxY - lobe * 1.55, width: lobe * 2, height: lobe * 2))
        }
        for j in 0..<ny {
            let y: CGFloat = rect.minY + rect.height * (CGFloat(j) + 0.5 + shift * 0.6) / CGFloat(ny)
            guard y < rect.maxY - lobe * 0.3 else { continue }
            p.addEllipse(in: CGRect(x: rect.minX - lobe * 0.45, y: y - lobe, width: lobe * 2, height: lobe * 2))
            p.addEllipse(in: CGRect(x: rect.maxX - lobe * 1.55, y: y - lobe, width: lobe * 2, height: lobe * 2))
        }
        return p
    }

    /// Deep Rose (Bloom): looking down into the heart of a rose.  Rings of
    /// petals overlap inward, from pale pink at the rim (brightest) through
    /// rose and crimson to a near-black maroon heart, each ring's edge a row
    /// of round petal lobes with a soft shadow beneath.  A thin dark line
    /// round the outside keeps the pale rim clear of a pale floor.  Still.
    private static func deepRose(_ ctx: inout GraphicsContext, _ size: CGSize) {
        let m: CGFloat = min(size.width, size.height)
        let layers: [Color] = [
            Color(red: 1.00, green: 0.78, blue: 0.86), Color(red: 0.96, green: 0.52, blue: 0.68),
            Color(red: 0.84, green: 0.26, blue: 0.46), Color(red: 0.58, green: 0.10, blue: 0.28),
            Color(red: 0.32, green: 0.04, blue: 0.14), Color(red: 0.09, green: 0.01, blue: 0.04),
        ]
        fill(&ctx, size, layers[0])
        let step: CGFloat = m * 0.066
        let lobe: CGFloat = max(2, m * 0.055)
        for k in 1..<layers.count {
            let r: CGRect = inset(size, step * CGFloat(k) + lobe * 0.45)
            let ring: Path = petalRing(r, lobe: lobe, corner: m * CGFloat(0.06 + 0.03 * Double(k)),
                                       offsetHalf: k % 2 == 0)
            // Shadow cast on the petals below, then the ring, then its lit edge.
            ctx.fill(ring.offsetBy(dx: 0, dy: -m * 0.012),
                     with: .color(Color(red: 0.30, green: 0.02, blue: 0.12).opacity(0.28)))
            ctx.fill(ring, with: .color(layers[k]))
            if k < layers.count - 1 {
                ctx.stroke(ring, with: .color(Color.white.opacity(0.16)), lineWidth: max(0.5, m * 0.008))
            }
        }
        ctx.stroke(Path(inset(size, 0.6)), with: .color(Color(red: 0.46, green: 0.08, blue: 0.22).opacity(0.80)),
                   lineWidth: 1.2)
    }

    /// Reef (Ocean): the edge of a coral reef dropping into open water.
    /// Ragged ledges step down from pale coral sand at the rim (brightest)
    /// through orange and pink coral to blue water and a near-black middle;
    /// small round corals and pores sit on the top ledge.  The warm, broken
    /// rim is what sets it apart from the smooth blue Deep End.  Still.
    private static func reef(_ ctx: inout GraphicsContext, _ size: CGSize) {
        let m: CGFloat = min(size.width, size.height)
        let layers: [Color] = [
            Color(red: 0.99, green: 0.86, blue: 0.72), Color(red: 0.98, green: 0.58, blue: 0.40),
            Color(red: 0.86, green: 0.34, blue: 0.42), Color(red: 0.14, green: 0.44, blue: 0.62),
            Color(red: 0.04, green: 0.20, blue: 0.40), Color(red: 0.01, green: 0.04, blue: 0.12),
        ]
        let step: CGFloat = m * 0.066
        for (k, color) in layers.enumerated() {
            let r: CGRect = inset(size, step * CGFloat(k))
            let layer: Path = k == 0
                ? Path(r)
                : raggedRect(r, step: max(3, m * 0.085), jitter: m * 0.020, seed: 0x2EEF_0000 + UInt64(k))
            if k > 0 {
                ctx.fill(layer.offsetBy(dx: 0, dy: -m * 0.010),
                         with: .color(Color(red: 0.02, green: 0.06, blue: 0.16).opacity(0.26)))
            }
            ctx.fill(layer, with: .color(color))
        }
        // Small corals and pores on the top ledge.
        var rng = SeededRNG(seed: 0x2EEF_00A1)
        let coralTints: [Color] = [Color(red: 1.00, green: 0.72, blue: 0.56), Color(red: 0.96, green: 0.44, blue: 0.52),
                                   Color(red: 0.99, green: 0.93, blue: 0.84)]
        for (i, spot) in edgeSpots(size, spacing: max(7, m * 0.16), seed: 0x2EEF_00B2).enumerated() {
            let depth: CGFloat = m * CGFloat(0.022 + 0.030 * rng.nextUnit())
            let c = CGPoint(x: spot.point.x + spot.inward.dx * depth, y: spot.point.y + spot.inward.dy * depth)
            let r: CGFloat = m * CGFloat(0.012 + 0.012 * rng.nextUnit())
            ctx.fill(Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r + r * 0.5, width: r * 2, height: r * 2)),
                     with: .color(Color(red: 0.50, green: 0.22, blue: 0.20).opacity(0.30)))
            ctx.fill(Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)),
                     with: .color(coralTints[i % coralTints.count]))
            if i % 3 == 0 {
                let pr: CGFloat = r * 0.36
                ctx.fill(Path(ellipseIn: CGRect(x: c.x - pr, y: c.y - pr, width: pr * 2, height: pr * 2)),
                         with: .color(Color(red: 0.62, green: 0.26, blue: 0.26).opacity(0.55)))
            }
        }
        ctx.stroke(Path(inset(size, 0.7)), with: .color(Color.white.opacity(0.65)), lineWidth: 1)
    }

    /// Pond (Golf): the water hazard.  A grass bank at the rim, a sand shelf,
    /// then teal water darkening in rounded steps to a near-black middle.  A
    /// lily pad floats by the bank, and one dim ripple opens slowly on the
    /// water (once every 8 seconds).  With `t` held at 0 it is a still picture.
    static func drawPond(in ctx: inout GraphicsContext, size: CGSize, t: Double) {
        let m: CGFloat = min(size.width, size.height)
        let layers: [Color] = [
            Color(red: 0.46, green: 0.72, blue: 0.30), Color(red: 0.86, green: 0.78, blue: 0.54),
            Color(red: 0.30, green: 0.66, blue: 0.66), Color(red: 0.12, green: 0.42, blue: 0.50),
            Color(red: 0.04, green: 0.22, blue: 0.32), Color(red: 0.01, green: 0.06, blue: 0.11),
        ]
        let step: CGFloat = m * 0.064
        for (k, color) in layers.enumerated() {
            let r: CGRect = inset(size, step * CGFloat(k))
            let layer: Path = k == 0 ? Path(r) : Path(roundedRect: r, cornerRadius: m * CGFloat(0.08 + 0.035 * Double(k)))
            ctx.fill(layer, with: .color(color))
            if k > 1 {
                ctx.stroke(layer, with: .color(Color(red: 0.01, green: 0.10, blue: 0.14).opacity(0.26)),
                           lineWidth: max(0.6, m * 0.012))
            }
        }
        // Grass blades leaning in from the bank.
        var rng = SeededRNG(seed: 0x90_4D_0001)
        for spot in edgeSpots(size, spacing: max(4, m * 0.085), seed: 0x90_4D_0002) {
            let len: CGFloat = m * CGFloat(0.030 + 0.030 * rng.nextUnit())
            let lean: CGFloat = CGFloat(rng.nextUnit() - 0.5) * len
            let tip = CGPoint(x: spot.point.x + spot.inward.dx * len + spot.along.dx * lean,
                              y: spot.point.y + spot.inward.dy * len + spot.along.dy * lean)
            line(&ctx, spot.point, tip, Color(red: 0.20, green: 0.46, blue: 0.14).opacity(0.80), max(0.7, m * 0.012))
        }
        // The waterline: a pale edge where water meets sand.
        let shore: CGRect = inset(size, step * 2)
        ctx.stroke(Path(roundedRect: shore, cornerRadius: m * 0.15),
                   with: .color(Color.white.opacity(0.45)), lineWidth: max(0.6, m * 0.010))
        // One slow, dim ripple on the water.
        let inner: CGRect = inset(size, step * 3)
        let phase: Double = (t / 8.0 + 0.35).truncatingRemainder(dividingBy: 1.0)
        let rc = CGPoint(x: inner.minX + inner.width * 0.62, y: inner.minY + inner.height * 0.58)
        let rr: CGFloat = m * CGFloat(0.03 + 0.15 * phase)
        var water = ctx
        water.clip(to: Path(roundedRect: shore, cornerRadius: m * 0.15))
        water.stroke(Path(ellipseIn: CGRect(x: rc.x - rr, y: rc.y - rr * 0.7, width: rr * 2, height: rr * 1.4)),
                     with: .color(Color.white.opacity(0.26 * (1.0 - phase))), lineWidth: max(0.6, m * 0.010))
        // A lily pad by the bank (a second, smaller one on roomy pits).
        func pad(_ c: CGPoint, _ r: CGFloat, _ notch: Double, _ flower: Bool, _ g: inout GraphicsContext) {
            var leaf = Path()
            leaf.move(to: c)
            leaf.addArc(center: c, radius: r, startAngle: .radians(notch + 0.35),
                        endAngle: .radians(notch - 0.35 + 2.0 * .pi), clockwise: false)
            leaf.closeSubpath()
            g.fill(leaf.offsetBy(dx: r * 0.10, dy: r * 0.16), with: .color(Color(red: 0.01, green: 0.10, blue: 0.14).opacity(0.35)))
            g.fill(leaf, with: .color(Color(red: 0.24, green: 0.56, blue: 0.24)))
            g.stroke(leaf, with: .color(Color(red: 0.60, green: 0.84, blue: 0.44).opacity(0.70)), lineWidth: max(0.5, r * 0.10))
            if flower {
                let fr: CGFloat = r * 0.30
                g.fill(Path(ellipseIn: CGRect(x: c.x - fr, y: c.y - fr, width: fr * 2, height: fr * 2)),
                       with: .color(Color(red: 1.00, green: 0.84, blue: 0.90)))
                g.fill(Path(ellipseIn: CGRect(x: c.x - fr * 0.4, y: c.y - fr * 0.4, width: fr * 0.8, height: fr * 0.8)),
                       with: .color(Color(red: 0.98, green: 0.80, blue: 0.28)))
            }
        }
        let padR: CGFloat = max(2.5, m * 0.075)
        pad(CGPoint(x: shore.minX + shore.width * 0.24, y: shore.minY + padR * 1.25), padR, 0.6, true, &ctx)
        if max(size.width, size.height) > m * 1.6 || m > 90 {
            pad(CGPoint(x: shore.maxX - shore.width * 0.20, y: shore.maxY - padR * 1.15), padR * 0.72, 3.4, false, &ctx)
        }
    }

    /// Nightclub: a sunken dance floor.  Dark plum steps down to a black
    /// middle; each step's edge carries a row of small warm bulbs, smaller
    /// and dimmer the deeper they sit.  The rows breathe slowly (a 5.5 second
    /// cycle, at most a fifth of their brightness), one step after the next.
    /// With `t` held at 0 it is a still picture.
    static func drawNightclub(in ctx: inout GraphicsContext, size: CGSize, t: Double) {
        let m: CGFloat = min(size.width, size.height)
        let layers: [Color] = [
            Color(red: 0.30, green: 0.12, blue: 0.36), Color(red: 0.21, green: 0.08, blue: 0.27),
            Color(red: 0.14, green: 0.05, blue: 0.19), Color(red: 0.08, green: 0.03, blue: 0.12),
            Color(red: 0.02, green: 0.01, blue: 0.035),
        ]
        let step: CGFloat = m * 0.075
        for (k, color) in layers.enumerated() {
            let r: CGRect = inset(size, step * CGFloat(k))
            ctx.fill(k == 0 ? Path(r) : Path(roundedRect: r, cornerRadius: m * 0.03), with: .color(color))
            if k > 0 {
                // The riser of the step, in shadow.
                ctx.stroke(Path(roundedRect: r, cornerRadius: m * 0.03),
                           with: .color(Color.black.opacity(0.40)), lineWidth: max(0.6, m * 0.014))
            }
        }
        let bulb = Color(red: 1.00, green: 0.86, blue: 0.52)
        var glow = ctx
        glow.blendMode = .plusLighter
        for k in 0..<4 {
            let r: CGRect = inset(size, step * (CGFloat(k) + 0.5))
            guard r.width > 4, r.height > 4 else { continue }
            let depthDim: Double = 1.0 - 0.20 * Double(k)
            let breath: Double = 0.90 + 0.10 * sin(t * 2.0 * .pi / 5.5 - Double(k) * 0.9)
            let level: Double = depthDim * breath
            let br: CGFloat = max(0.9, m * CGFloat(0.020 - 0.003 * Double(k)))
            let spacing: CGFloat = max(br * 4.2, m * 0.10)
            let nx: Int = max(2, Int(r.width / spacing))
            let ny: Int = max(2, Int(r.height / spacing))
            var spots: [CGPoint] = []
            for i in 0...nx {
                let x: CGFloat = r.minX + r.width * CGFloat(i) / CGFloat(nx)
                spots.append(CGPoint(x: x, y: r.minY))
                spots.append(CGPoint(x: x, y: r.maxY))
            }
            if ny > 1 {
                for j in 1..<ny {
                    let y: CGFloat = r.minY + r.height * CGFloat(j) / CGFloat(ny)
                    spots.append(CGPoint(x: r.minX, y: y))
                    spots.append(CGPoint(x: r.maxX, y: y))
                }
            }
            for c in spots {
                glow.fill(Path(ellipseIn: CGRect(x: c.x - br * 2.4, y: c.y - br * 2.4, width: br * 4.8, height: br * 4.8)),
                          with: .radialGradient(Gradient(colors: [bulb.opacity(0.30 * level), .clear]),
                                                center: c, startRadius: 0, endRadius: br * 2.4))
                ctx.fill(Path(ellipseIn: CGRect(x: c.x - br, y: c.y - br, width: br * 2, height: br * 2)),
                         with: .color(bulb.opacity(0.95 * level)))
                ctx.fill(Path(ellipseIn: CGRect(x: c.x - br * 0.45, y: c.y - br * 0.55, width: br * 0.7, height: br * 0.7)),
                         with: .color(Color.white.opacity(0.80 * level)))
            }
        }
    }

    /// Sideline: a white out-of-bounds line along the rim.
    private static func sideline(_ ctx: inout GraphicsContext, _ size: CGSize) {
        let m = min(size.width, size.height)
        fill(&ctx, size, Color(red: 0.13, green: 0.13, blue: 0.15))
        ctx.stroke(Path(inset(size, m * 0.09)),
                   with: .color(Color.white.opacity(0.9)), lineWidth: max(1.5, m * 0.055))
    }

    /// Pocket: a stitched leather pocket rim with a hint of net inside.
    private static func pocket(_ ctx: inout GraphicsContext, _ size: CGSize) {
        let m = min(size.width, size.height)
        fill(&ctx, size, Color(red: 0.04, green: 0.05, blue: 0.04))
        let inner = inset(size, m * 0.16)
        let span: CGFloat = size.width + size.height
        let gap: CGFloat = max(3, m * 0.11)
        let net = Color(white: 0.85).opacity(0.13)
        ctx.drawLayer { l in
            l.clip(to: Path(inner))
            var x: CGFloat = -span
            while x < span {
                var a = Path()
                a.move(to: CGPoint(x: x, y: 0))
                a.addLine(to: CGPoint(x: x + span, y: span))
                var b = Path()
                b.move(to: CGPoint(x: x, y: 0))
                b.addLine(to: CGPoint(x: x - span, y: span))
                l.stroke(a, with: .color(net), lineWidth: 0.6)
                l.stroke(b, with: .color(net), lineWidth: 0.6)
                x += gap
            }
        }
        let band = Path(inset(size, m * 0.065))
        ctx.stroke(band, with: .color(Color(red: 0.36, green: 0.20, blue: 0.10)), lineWidth: m * 0.13)
        ctx.stroke(band, with: .color(Color(red: 0.86, green: 0.71, blue: 0.46).opacity(0.7)),
                   style: StrokeStyle(lineWidth: 0.8, dash: [3, 2.5]))
    }

    // MARK: Pits with gentle motion

    /// Graveyard (Haunted): an open grave.  A rim of turned earth with loose
    /// clods, soil walls stepping down into the dark, a headstone at the far
    /// end, and thin smoke rising slowly out of the hole.
    static func drawGraveyard(in ctx: inout GraphicsContext, size: CGSize, t: Double) {
        let w = size.width
        let h = size.height
        let m = min(w, h)
        // Turned earth around the opening.
        fill(&ctx, size, Color(red: 0.36, green: 0.26, blue: 0.17))
        var rng = SeededRNG(seed: 0x6EA7_0002)
        let clodLight = Color(red: 0.50, green: 0.38, blue: 0.26)
        let clodDark = Color(red: 0.22, green: 0.15, blue: 0.09)
        let clodCount: Int = max(8, Int((w + h) * 2 / max(4, m * 0.16)))
        for _ in 0..<clodCount {
            let edge: Int = Int(rng.nextUnit() * 4)
            let f: CGFloat = CGFloat(rng.nextUnit())
            let d: CGFloat = m * 0.055 * CGFloat(rng.nextUnit())
            let cr: CGFloat = m * (0.018 + 0.024 * CGFloat(rng.nextUnit()))
            let light: Bool = rng.nextUnit() < 0.5
            var pt = CGPoint(x: f * w, y: d)
            if edge == 1 { pt = CGPoint(x: f * w, y: h - d) }
            if edge == 2 { pt = CGPoint(x: d, y: f * h) }
            if edge == 3 { pt = CGPoint(x: w - d, y: f * h) }
            ctx.fill(Path(ellipseIn: CGRect(x: pt.x - cr, y: pt.y - cr * 0.8, width: cr * 2, height: cr * 1.6)),
                     with: .color(light ? clodLight : clodDark))
        }
        // A thin pale lip of dry earth round the opening: the brightest part
        // of the pit, so the grave reads as a hole on the dark Fog floor.
        ctx.stroke(Path(inset(size, 0.7)), with: .color(Color(red: 0.72, green: 0.62, blue: 0.46).opacity(0.85)),
                   lineWidth: 1.2)
        // Soil walls stepping down.
        let soil: [Color] = [
            Color(red: 0.24, green: 0.16, blue: 0.10), Color(red: 0.16, green: 0.105, blue: 0.065),
            Color(red: 0.10, green: 0.065, blue: 0.04), Color(red: 0.045, green: 0.03, blue: 0.022),
        ]
        let step: CGFloat = m * 0.075
        for (k, color) in soil.enumerated() {
            let r = inset(size, m * 0.07 + step * CGFloat(k))
            let wall = raggedRect(r, step: max(3, m * 0.07), jitter: m * 0.014,
                                  seed: 0x6EA7_1000 + UInt64(k))
            ctx.fill(wall, with: .color(color))
        }
        // Pale roots poking out of the first wall.
        if m >= 24 {
            let rootColor = Color(red: 0.62, green: 0.54, blue: 0.40).opacity(0.55)
            for spot in edgeSpots(size, spacing: max(10, m * 0.34), seed: 0x6EA7_2000) {
                let start = CGPoint(x: spot.point.x + spot.inward.dx * m * 0.08,
                                    y: spot.point.y + spot.inward.dy * m * 0.08)
                let reach: CGFloat = m * (0.05 + 0.05 * CGFloat(rng.nextUnit()))
                let slip: CGFloat = (CGFloat(rng.nextUnit()) - 0.5) * m * 0.06
                let end = CGPoint(x: start.x + spot.inward.dx * reach + spot.along.dx * slip,
                                  y: start.y + spot.inward.dy * reach + spot.along.dy * slip)
                line(&ctx, start, end, rootColor, 0.7)
            }
        }
        // Headstone at the far (top) end.
        if w >= 22 {
            let sw: CGFloat = min(w * 0.34, m * 0.30)
            let sh: CGFloat = m * 0.20
            let x: CGFloat = w / 2 - sw / 2
            let y: CGFloat = m * 0.012
            var stone = Path()
            stone.addRect(CGRect(x: x, y: y + sw * 0.35, width: sw, height: max(1, sh - sw * 0.35)))
            stone.addEllipse(in: CGRect(x: x, y: y, width: sw, height: sw * 0.7))
            ctx.fill(stone, with: .linearGradient(Gradient(colors: [
                        Color(red: 0.62, green: 0.64, blue: 0.66),
                        Color(red: 0.34, green: 0.36, blue: 0.38)]),
                        startPoint: CGPoint(x: x, y: y), endPoint: CGPoint(x: x + sw, y: y + sh)))
            // Two worn lines of engraving.
            let engraving = Color.black.opacity(0.40)
            line(&ctx, CGPoint(x: x + sw * 0.24, y: y + sh * 0.42),
                 CGPoint(x: x + sw * 0.76, y: y + sh * 0.42), engraving, 0.8)
            line(&ctx, CGPoint(x: x + sw * 0.32, y: y + sh * 0.62),
                 CGPoint(x: x + sw * 0.68, y: y + sh * 0.62), engraving, 0.8)
        }
        // Smoke rising slowly out of the grave.
        let smoke = Color(red: 0.80, green: 0.84, blue: 0.82)
        for i in 0..<3 {
            let seed: Double = Double(i) * 0.37 + 0.11
            for j in 0..<4 {
                let cycle: Double = (t * 0.09 + seed + Double(j) * 0.25).truncatingRemainder(dividingBy: 1.0)
                let drift: Double = sin(cycle * 5.0 + seed * 9.0 + t * 0.3)
                let px: CGFloat = w * CGFloat(0.35 + 0.15 * Double(i)) + CGFloat(drift) * m * 0.06
                let py: CGFloat = h * CGFloat(0.74 - 0.62 * cycle)
                let pr: CGFloat = m * CGFloat(0.07 + 0.10 * cycle)
                let alpha: Double = 0.22 * sin(cycle * Double.pi)
                let c = CGPoint(x: px, y: py)
                ctx.fill(Path(ellipseIn: CGRect(x: px - pr, y: py - pr, width: pr * 2, height: pr * 2)),
                         with: .radialGradient(Gradient(colors: [smoke.opacity(alpha), .clear]),
                                               center: c, startRadius: 0, endRadius: pr))
            }
        }
    }

    /// Aurora (Aurora set): the pit is full of northern lights — tall
    /// curtains of green, teal and violet swaying slowly side by side over a
    /// dark indigo depth with a few stars.  The middle stays dark, so it still
    /// reads as a hole.
    static func drawAurora(in ctx: inout GraphicsContext, size: CGSize, t: Double) {
        let w = size.width
        let h = size.height
        let m = min(w, h)
        fill(&ctx, size, Color(red: 0.02, green: 0.03, blue: 0.09))
        var rng = SeededRNG(seed: 0xA0E0_0001)
        for _ in 0..<10 {
            let p = CGPoint(x: CGFloat(rng.nextUnit()) * w, y: CGFloat(rng.nextUnit()) * h)
            let r: CGFloat = 0.5 + 0.5 * CGFloat(rng.nextUnit())
            ctx.fill(Path(ellipseIn: CGRect(x: p.x - r, y: p.y - r, width: r * 2, height: r * 2)),
                     with: .color(Color.white.opacity(0.45)))
        }
        let count: Int = max(3, min(7, Int(w / max(1, m * 0.30))))
        var glow = ctx
        glow.blendMode = .plusLighter
        let steps: Int = 10
        for i in 0..<count {
            let f: Double = (Double(i) + 0.5) / Double(count)
            let hue: Double = 0.38 + 0.40 * f                    // green → teal → violet across the pit
            let col = Color(hue: hue, saturation: 0.75, brightness: 1.0)
            let ph: Double = Double(i) * 1.7
            let baseX: CGFloat = w * CGFloat(f) + CGFloat(sin(t * 0.35 + ph)) * w * 0.04
            let bandW: CGFloat = w / CGFloat(count) * 0.72
            var left: [CGPoint] = []
            var right: [CGPoint] = []
            var spine: [CGPoint] = []
            for sIdx in 0...steps {
                let yf: Double = Double(sIdx) / Double(steps)
                let sway: CGFloat = CGFloat(sin(t * 0.5 + ph + yf * 3.2)) * bandW * 0.30
                let pinch: Double = 0.30 + 0.70 * sin(yf * Double.pi)
                let half: CGFloat = bandW * 0.5 * CGFloat(pinch)
                let y: CGFloat = h * CGFloat(yf)
                left.append(CGPoint(x: baseX + sway - half, y: y))
                right.append(CGPoint(x: baseX + sway + half, y: y))
                spine.append(CGPoint(x: baseX + sway, y: y))
            }
            let rightBack: [CGPoint] = Array(right.reversed())
            let band = polygon(left + rightBack)
            let fade = Gradient(stops: [
                .init(color: col.opacity(0.0), location: 0.0),
                .init(color: col.opacity(0.55), location: 0.25),
                .init(color: col.opacity(0.32), location: 0.70),
                .init(color: col.opacity(0.0), location: 1.0),
            ])
            glow.fill(band, with: .linearGradient(fade, startPoint: CGPoint(x: baseX, y: 0),
                                                  endPoint: CGPoint(x: baseX, y: h)))
            var thread = Path()
            thread.addLines(spine)
            glow.stroke(thread, with: .color(col.opacity(0.38)), lineWidth: max(0.8, bandW * 0.10))
        }
        // Keep the middle dark.
        let c = CGPoint(x: w / 2, y: h / 2)
        ctx.fill(Path(ellipseIn: inset(size, m * 0.14)),
                 with: .radialGradient(Gradient(colors: [
                    Color(red: 0.01, green: 0.015, blue: 0.05).opacity(0.78), .clear]),
                    center: c, startRadius: 0, endRadius: max(w, h) * 0.42))
    }

    /// Evil (Lava Flow): a demon's pit.  Basalt ledges step down into the
    /// dark, each lip lined with a lava seam that glows and dims slowly; in
    /// the blackness at the bottom a pair of ember eyes blinks now and then,
    /// and a few sparks drift up.  `still` (Reduce Motion) skips the sparks
    /// and keeps the eyes open.
    static func drawEvil(in ctx: inout GraphicsContext, size: CGSize, t: Double, still: Bool) {
        let w = size.width
        let h = size.height
        let m = min(w, h)
        fill(&ctx, size, Color(red: 0.20, green: 0.085, blue: 0.06))
        let rock: [Color] = [
            Color(red: 0.24, green: 0.105, blue: 0.075), Color(red: 0.15, green: 0.06, blue: 0.045),
            Color(red: 0.085, green: 0.032, blue: 0.028), Color(red: 0.035, green: 0.012, blue: 0.012),
        ]
        let step: CGFloat = m * 0.085
        let seamWide = Color(red: 1.00, green: 0.40, blue: 0.06)
        let seamCore = Color(red: 1.00, green: 0.80, blue: 0.32)
        for (k, color) in rock.enumerated() {
            let r = inset(size, step * (CGFloat(k) + 0.5))
            let ledge = raggedRect(r, step: max(3, m * 0.08), jitter: m * 0.016,
                                   seed: 0xE71_0000 + UInt64(k))
            ctx.fill(ledge, with: .color(color))
            let pulse: Double = 0.86 + 0.14 * sin(t * 0.8 - Double(k) * 0.9)
            let seam: Double = (0.85 - 0.20 * Double(k)) * pulse
            ctx.stroke(ledge, with: .color(seamWide.opacity(seam * 0.45)), lineWidth: max(1.6, m * 0.035))
            ctx.stroke(ledge, with: .color(seamCore.opacity(seam)), lineWidth: max(0.7, m * 0.012))
        }
        // A faint red glow far below.
        let c = CGPoint(x: w / 2, y: h / 2)
        let deepR: CGFloat = m * 0.26
        ctx.fill(Path(ellipseIn: CGRect(x: c.x - deepR, y: c.y - deepR, width: deepR * 2, height: deepR * 2)),
                 with: .radialGradient(Gradient(colors: [
                    Color(red: 0.75, green: 0.10, blue: 0.02).opacity(0.28), .clear]),
                    center: c, startRadius: 0, endRadius: deepR))
        // The eyes.
        if m >= 22 {
            // One slow blink about every 9 s (a rare event, never a flash).
            let blinkCycle: Double = (t * 0.11).truncatingRemainder(dividingBy: 1.0)
            let blinking: Double = abs(blinkCycle / 0.06 * 2.0 - 1.0)
            let open: Double = (still || blinkCycle >= 0.06) ? 1.0 : max(0.15, blinking)
            let ew: CGFloat = m * 0.085
            let eh: CGFloat = m * 0.040 * CGFloat(open)
            let gap: CGFloat = m * 0.075
            // Dull embers, not lamps: the bottom of the pit must stay dark
            // (quality standard: decoration in a pit's core stays dim).
            let iris = Color(red: 0.86, green: 0.36, blue: 0.06).opacity(0.62)
            for side in [CGFloat(-1), CGFloat(1)] {
                let ex: CGFloat = c.x + side * gap
                let outer = CGPoint(x: ex + side * ew / 2, y: c.y - eh * 0.7)
                let inner = CGPoint(x: ex - side * ew / 2, y: c.y + eh * 0.7)
                var eye = Path()
                eye.move(to: outer)
                eye.addQuadCurve(to: inner, control: CGPoint(x: ex, y: c.y - eh * 1.3))
                eye.addQuadCurve(to: outer, control: CGPoint(x: ex, y: c.y + eh * 1.3))
                let halo: CGFloat = ew * 0.9
                ctx.fill(Path(ellipseIn: CGRect(x: ex - halo, y: c.y - halo, width: halo * 2, height: halo * 2)),
                         with: .radialGradient(Gradient(colors: [iris.opacity(0.22), .clear]),
                                               center: CGPoint(x: ex, y: c.y), startRadius: 0, endRadius: halo))
                ctx.fill(eye, with: .color(iris))
                let slitW: CGFloat = ew * 0.14
                ctx.fill(Path(ellipseIn: CGRect(x: ex - slitW / 2, y: c.y - eh * 0.6, width: slitW, height: eh * 1.2)),
                         with: .color(Color.black.opacity(0.85)))
            }
        }
        // A few sparks drifting up.
        if !still {
            var sparkCtx = ctx
            sparkCtx.blendMode = .plusLighter
            var rng = SeededRNG(seed: 0xE3B1_0F1A)
            let sparks: Int = max(3, min(7, Int(w / 18)))
            for _ in 0..<sparks {
                let lane: CGFloat = 0.2 + 0.6 * CGFloat(rng.nextUnit())
                let speed: Double = 0.06 + rng.nextUnit() * 0.06
                let phase: Double = rng.nextUnit()
                let rise: Double = (t * speed + phase).truncatingRemainder(dividingBy: 1.0)
                let ex: CGFloat = lane * w + CGFloat(sin(t * 0.9 + phase * 10)) * w * 0.03
                let ey: CGFloat = h * (0.85 - 0.75 * CGFloat(rise))
                let fade: Double = sin(rise * Double.pi)
                let er: CGFloat = 0.7 + CGFloat(rng.nextUnit()) * 0.9
                sparkCtx.fill(Path(ellipseIn: CGRect(x: ex - er, y: ey - er, width: er * 2, height: er * 2)),
                              with: .color(Color(red: 1.0, green: 0.60, blue: 0.20).opacity(0.65 * fade)))
            }
        }
    }

    /// Moonlit (Cosmos): a moonlit well.  Pale masonry at the rim steps down
    /// through blue shadow to dark, still water, where a small crescent of
    /// moonlight and a few stars are reflected and shimmer slowly.
    static func drawMoonlit(in ctx: inout GraphicsContext, size: CGSize, t: Double) {
        let w = size.width
        let h = size.height
        let m = min(w, h)
        let layers: [Color] = [
            Color(red: 0.80, green: 0.85, blue: 0.95), Color(red: 0.52, green: 0.60, blue: 0.80),
            Color(red: 0.28, green: 0.35, blue: 0.58), Color(red: 0.12, green: 0.16, blue: 0.34),
            Color(red: 0.035, green: 0.05, blue: 0.13),
        ]
        let step: CGFloat = m * 0.07
        for (k, color) in layers.enumerated() {
            let r = inset(size, step * CGFloat(k))
            let ring: Path = k == 0 ? Path(r) : Path(roundedRect: r, cornerRadius: m * 0.05)
            ctx.fill(ring, with: .color(color))
            if k > 0 {
                ctx.stroke(ring, with: .color(Color.white.opacity(0.20 - 0.03 * Double(k))), lineWidth: 0.7)
            }
        }
        // Mortar joints across the pale rim.
        let joint = Color(red: 0.40, green: 0.46, blue: 0.62).opacity(0.55)
        for spot in edgeSpots(size, spacing: max(8, m * 0.24), seed: 0x300_1175) {
            let end = CGPoint(x: spot.point.x + spot.inward.dx * step, y: spot.point.y + spot.inward.dy * step)
            line(&ctx, spot.point, end, joint, 0.7)
        }
        let c = CGPoint(x: w / 2, y: h / 2)
        // Star reflections on the water.
        var rng = SeededRNG(seed: 0x300_1176)
        let core = inset(size, step * 4.4)
        for i in 0..<5 {
            let sx: CGFloat = core.minX + CGFloat(rng.nextUnit()) * core.width
            let sy: CGFloat = core.minY + CGFloat(rng.nextUnit()) * core.height
            let tw: Double = 0.35 + 0.25 * sin(t * 0.7 + Double(i) * 1.9)
            ctx.fill(Path(ellipseIn: CGRect(x: sx - 0.5, y: sy - 0.5, width: 1.0, height: 1.0)),
                     with: .color(Color.white.opacity(tw)))
        }
        // The crescent of moonlight.
        if m >= 18 {
            let cr: CGFloat = m * 0.085
            let shimmer: Double = 0.78 + 0.22 * sin(t * 0.9)
            let wobble: CGFloat = CGFloat(sin(t * 0.6)) * cr * 0.10
            let mc = CGPoint(x: c.x + wobble, y: c.y)
            let haloR: CGFloat = cr * 2.4
            ctx.fill(Path(ellipseIn: CGRect(x: mc.x - haloR, y: mc.y - haloR, width: haloR * 2, height: haloR * 2)),
                     with: .radialGradient(Gradient(colors: [
                        Color(red: 0.75, green: 0.84, blue: 1.00).opacity(0.22 * shimmer), .clear]),
                        center: mc, startRadius: 0, endRadius: haloR))
            let moonDisc = Path(ellipseIn: CGRect(x: mc.x - cr, y: mc.y - cr, width: cr * 2, height: cr * 2))
            let bite: CGFloat = cr * 0.88
            let biteDisc = Path(ellipseIn: CGRect(x: mc.x + cr * 0.42 - bite, y: mc.y - cr * 0.12 - bite,
                                                  width: bite * 2, height: bite * 2))
            // Inside the moon's disc: pale light, then the water color bites
            // it into a crescent.
            var moon = ctx
            moon.clip(to: moonDisc)
            moon.fill(moonDisc, with: .color(Color(red: 0.93, green: 0.96, blue: 1.00).opacity(0.90 * shimmer)))
            moon.fill(biteDisc, with: .color(layers[4]))
            // One soft ripple under it.
            var ripple = Path()
            ripple.addEllipse(in: CGRect(x: mc.x - cr * 1.5, y: mc.y + cr * 1.15, width: cr * 3.0, height: cr * 0.5))
            ctx.stroke(ripple, with: .color(Color(red: 0.75, green: 0.84, blue: 1.00).opacity(0.16 * shimmer)),
                       lineWidth: 0.6)
        }
    }

    // — Quality round: Winter —
    /// Crevasse (Winter; id `twilight`): a crack in deep snow.  A bright snow
    /// lip, then ledges of ice stepping down from pale blue through glacier
    /// blue to black, with a few icicles hanging in from the rim.  Still.
    private static func crevasse(_ ctx: inout GraphicsContext, _ size: CGSize) {
        let m = min(size.width, size.height)
        let layers: [Color] = [
            Color(red: 0.93, green: 0.96, blue: 1.00), Color(red: 0.70, green: 0.85, blue: 0.98),
            Color(red: 0.42, green: 0.66, blue: 0.92), Color(red: 0.20, green: 0.42, blue: 0.74),
            Color(red: 0.08, green: 0.20, blue: 0.46), Color(red: 0.02, green: 0.06, blue: 0.18),
        ]
        let step: CGFloat = m * 0.062
        for (k, color) in layers.enumerated() {
            let r = inset(size, step * CGFloat(k))
            let layer: Path = k == 0
                ? Path(r)
                : raggedRect(r, step: max(3, m * 0.08), jitter: m * 0.016,
                             seed: 0xC2E7_A550 + UInt64(k))
            ctx.fill(layer, with: .color(color))
        }
        // Icicles: thin pale spikes from the snow lip toward the dark.
        var rng = SeededRNG(seed: 0x1C1C_1E05)
        for spot in edgeSpots(size, spacing: max(7, m * 0.20), seed: 0x1C1C_0001) {
            let len: CGFloat = m * CGFloat(0.10 + 0.10 * rng.nextUnit())
            let half: CGFloat = max(0.8, m * 0.016)
            let base = CGPoint(x: spot.point.x + spot.inward.dx * step * 0.6,
                               y: spot.point.y + spot.inward.dy * step * 0.6)
            let tip = CGPoint(x: base.x + spot.inward.dx * len, y: base.y + spot.inward.dy * len)
            let icicle = polygon([
                CGPoint(x: base.x - spot.along.dx * half, y: base.y - spot.along.dy * half),
                CGPoint(x: base.x + spot.along.dx * half, y: base.y + spot.along.dy * half),
                tip,
            ])
            ctx.fill(icicle, with: .color(Color.white.opacity(0.80)))
        }
    }

    // — Quality round: Abyssal Depths —
    /// Sea Vent (Abyssal Depths): ledges of black basalt stepping down to a
    /// vent whose mouth glows dull orange around a black throat.  Specks of
    /// blue-green sea-glow sit on the ledges and pulse slowly, and a few small
    /// bubbles drift up out of the vent.  `t` = 0 gives the still frame.
    static func drawVent(in ctx: inout GraphicsContext, size: CGSize, t: Double) {
        let m = min(size.width, size.height)
        let cx: CGFloat = size.width / 2, cy: CGFloat = size.height / 2
        fill(&ctx, size, Color(red: 0.02, green: 0.04, blue: 0.07))
        let ledges: [Color] = [
            Color(red: 0.17, green: 0.21, blue: 0.27), Color(red: 0.12, green: 0.15, blue: 0.20),
            Color(red: 0.08, green: 0.10, blue: 0.14), Color(red: 0.04, green: 0.06, blue: 0.09),
        ]
        let step: CGFloat = m * 0.075
        for (k, color) in ledges.enumerated() {
            let r = inset(size, step * CGFloat(k))
            let layer: Path = k == 0
                ? Path(r)
                : raggedRect(r, step: max(3, m * 0.09), jitter: m * 0.018,
                             seed: 0x5EA0_7E00 + UInt64(k))
            ctx.fill(layer, with: .color(color))
        }
        // Sea-glow specks on the upper ledges.
        var rng = SeededRNG(seed: 0x5EA0_0B10)
        var glow = ctx
        glow.blendMode = .plusLighter
        for spot in edgeSpots(size, spacing: max(8, m * 0.26), seed: 0x5EA0_0001) {
            let depth: CGFloat = step * CGFloat(0.5 + 1.4 * rng.nextUnit())
            let phase: Double = rng.nextUnit() * 6.283
            let pt = CGPoint(x: spot.point.x + spot.inward.dx * depth, y: spot.point.y + spot.inward.dy * depth)
            let a: Double = 0.40 + 0.25 * sin(t * 0.8 + phase)
            let r: CGFloat = max(0.8, m * 0.016)
            glow.fill(Path(ellipseIn: CGRect(x: pt.x - r * 2.4, y: pt.y - r * 2.4, width: r * 4.8, height: r * 4.8)),
                      with: .radialGradient(Gradient(colors: [Color(red: 0.20, green: 0.95, blue: 0.80).opacity(a * 0.5), .clear]),
                                            center: pt, startRadius: 0, endRadius: r * 2.4))
            glow.fill(Path(ellipseIn: CGRect(x: pt.x - r, y: pt.y - r, width: r * 2, height: r * 2)),
                      with: .color(Color(red: 0.55, green: 1.00, blue: 0.90).opacity(a)))
        }
        // The vent mouth: a dull orange glow around a black throat.
        let vr: CGFloat = m * 0.24
        let pulse: Double = 0.80 + 0.20 * sin(t * 0.9)
        ctx.fill(Path(ellipseIn: CGRect(x: cx - vr, y: cy - vr, width: vr * 2, height: vr * 2)),
                 with: .radialGradient(Gradient(stops: [
                    .init(color: Color.black, location: 0.00),
                    .init(color: Color.black, location: 0.42),
                    .init(color: Color(red: 0.98, green: 0.46, blue: 0.10).opacity(0.80 * pulse), location: 0.58),
                    .init(color: Color(red: 0.70, green: 0.14, blue: 0.04).opacity(0.45 * pulse), location: 0.78),
                    .init(color: Color.clear, location: 1.00),
                 ]), center: CGPoint(x: cx, y: cy), startRadius: 0, endRadius: vr))
        // Bubbles drifting up out of the throat.
        for i in 0..<6 {
            let seed: Double = Double(i) * 0.618
            let u: Double = (t * 0.16 + seed).truncatingRemainder(dividingBy: 1.0)
            let sway: CGFloat = CGFloat(sin(seed * 9.0 + u * 5.0)) * m * 0.07 * CGFloat(u)
            let bx: CGFloat = cx + sway + CGFloat(seed.truncatingRemainder(dividingBy: 0.3) - 0.15) * m * 0.2
            let by: CGFloat = cy - CGFloat(u) * m * 0.40
            let br: CGFloat = max(0.7, m * CGFloat(0.014 + 0.012 * seed.truncatingRemainder(dividingBy: 1.0)))
            let a: Double = (1.0 - u) * 0.65
            ctx.stroke(Path(ellipseIn: CGRect(x: bx - br, y: by - br, width: br * 2, height: br * 2)),
                       with: .color(Color(red: 0.70, green: 0.95, blue: 1.00).opacity(a)), lineWidth: max(0.5, m * 0.008))
        }
    }
}

// — Quality-standard audit: Citrus —
extension PitOverlayView {
    /// Tide Pool: the still pool plus a slow tide (see `PitArt.drawTidePool`).
    /// Held still under Reduce Motion.
    var tidePoolPitOverlay: some View {
        TimelineView(.animation(minimumInterval: cosmeticMotion.frameInterval(1.0 / 20.0),
                                paused: reduceMotion || cosmeticMotion.isPaused(reduceMotion: reduceMotion))) { tl in
            Canvas { ctx, size in
                let t: Double = heroTime ?? (reduceMotion ? 0.0 : tl.date.timeIntervalSinceReferenceDate)
                PitArt.drawTidePool(in: &ctx, size: size, t: t)
            }
        }
        .allowsHitTesting(false)
    }
}

// — Quality round: Abyssal Depths —
extension PitOverlayView {
    /// Sea Vent: basalt ledges, slow sea-glow, a glowing vent mouth and
    /// rising bubbles (see `PitArt.drawVent`).  Held still under Reduce Motion.
    var ventPitOverlay: some View {
        TimelineView(.animation(minimumInterval: cosmeticMotion.frameInterval(1.0 / 20.0),
                                paused: reduceMotion || cosmeticMotion.isPaused(reduceMotion: reduceMotion))) { tl in
            Canvas { ctx, size in
                let t: Double = heroTime ?? (reduceMotion ? 0.0 : tl.date.timeIntervalSinceReferenceDate)
                PitArt.drawVent(in: &ctx, size: size, t: t)
            }
        }
        .allowsHitTesting(false)
    }
}

/// Inset-shadow + centre-pooling overlay that gives a hole visual depth.
struct PitDepthShade: View {
    let width: CGFloat
    let height: CGFloat
    var body: some View { pitDepthShade(width: width, height: height) }

    /// Inset-shadow + centre-pooling overlay that gives a hole visual depth.
    /// Sized to the hole rect so the rim shadow scales with the opening.
    private func pitDepthShade(width w: CGFloat, height h: CGFloat) -> some View {
        let minDim = min(w, h)
        return ZStack {
            // Centre pooling — darkest in the middle, fading out toward the
            // rim, so the floor of the pit feels far below.
            Rectangle()
                .fill(
                    RadialGradient(
                        gradient: Gradient(colors: [
                            Color.black.opacity(0.45),
                            Color.black.opacity(0.0),
                        ]),
                        center: .center,
                        startRadius: 0,
                        endRadius: max(w, h) * 0.62
                    )
                )
                .blendMode(.multiply)
            // Inset rim shadow — a blurred dark border hugging the opening.
            Rectangle()
                .strokeBorder(Color.black.opacity(0.55),
                              lineWidth: max(3, minDim * 0.12))
                .blur(radius: max(2, minDim * 0.07))
                .blendMode(.multiply)
        }
        .allowsHitTesting(false)
    }
}

/// Paper-world floor textures (ruled lines, graph grid, parchment, …).
/// Draws nothing for other floors.
struct PaperFloorOverlayView: View, Equatable {
    let floor: Floor
    var body: some View {
        GeometryReader { geo in paperFloorOverlay(geo: geo) }
    }

    /// Sub-theme floor overlays for the Paper world (L51-100).
    /// Returns an empty view for non-paper themes so the call site can
    /// stay simple.
    @ViewBuilder
    private func paperFloorOverlay(geo: GeometryProxy) -> some View {
        switch floor {
        case .notebook:  notebookRules(geo: geo)
        case .graph:     graphGrid(geo: geo)
        case .parchment: parchmentTexture(geo: geo)
        case .sketch:    sketchGrain(geo: geo)
        case .origami:   origamiFolds(geo: geo)
        // Themed Standard floors: static, low-contrast textures with
        // deterministic seeds and no clock, so they never move, never
        // compete with the ball and cost nothing per frame.
        case .meadow:     meadowFloor
        case .ember:      emberFloor
        case .blueprint:  blueprintFloor
        case .velvet:     velvetFloor
        case .sunset:     sunsetFloor
        case .mirage:     mirageFloor
        case .grove:      groveFloor
        case .goldLeaf:   goldLeafFloor
        case .desert:     desertFloor
        case .stormcloud: stormcloudFloor
        case .sugar:      sugarFloor
        case .fog:        EmptyView()   // drawn by FloorOverlayView (flagstones + drifting fog)
        case .court:      courtFloor
        case .scorched:   scorchedFloor
        case .shallows:   shallowsFloor
        case .twilight:   snowfieldFloor       // Quality round: Winter's Snowfield (id twilight)
        case .petalPath:  petalPathFloor       // Standard audit: Bloom
        default:         EmptyView()
        }
    }

    // ── Notebook: horizontal pale-blue ruled lines + red margin ─────────
    private func notebookRules(geo: GeometryProxy) -> some View {
        Canvas { ctx, size in
            let lineColor = Color(red: 0.66, green: 0.78, blue: 0.92).opacity(0.70)
            let marginColor = Color(red: 0.90, green: 0.42, blue: 0.42).opacity(0.55)
            let spacing: CGFloat = 26
            var y: CGFloat = spacing
            while y < size.height {
                var path = Path()
                path.move(to: CGPoint(x: 0, y: y))
                path.addLine(to: CGPoint(x: size.width, y: y))
                ctx.stroke(path, with: .color(lineColor), lineWidth: 0.8)
                y += spacing
            }
            // Red left margin
            var margin = Path()
            margin.move(to: CGPoint(x: size.width * 0.15, y: 0))
            margin.addLine(to: CGPoint(x: size.width * 0.15, y: size.height))
            ctx.stroke(margin, with: .color(marginColor), lineWidth: 1.2)
        }
    }

    // ── Graph: pale green grid ───────────────────────────────────────────
    private func graphGrid(geo: GeometryProxy) -> some View {
        Canvas { ctx, size in
            let color = Color(red: 0.55, green: 0.78, blue: 0.65).opacity(0.55)
            let step: CGFloat = 18
            var x: CGFloat = 0
            while x < size.width {
                var path = Path()
                path.move(to: CGPoint(x: x, y: 0))
                path.addLine(to: CGPoint(x: x, y: size.height))
                ctx.stroke(path, with: .color(color), lineWidth: 0.5)
                x += step
            }
            var y: CGFloat = 0
            while y < size.height {
                var path = Path()
                path.move(to: CGPoint(x: 0, y: y))
                path.addLine(to: CGPoint(x: size.width, y: y))
                ctx.stroke(path, with: .color(color), lineWidth: 0.5)
                y += step
            }
        }
    }

    // ── Parchment: warm vignette + scattered subtle specks ──────────────
    private func parchmentTexture(geo: GeometryProxy) -> some View {
        Canvas { ctx, size in
            // Warm vignette toward edges
            ctx.fill(
                Path(CGRect(origin: .zero, size: size)),
                with: .radialGradient(
                    Gradient(stops: [
                        .init(color: .clear, location: 0.40),
                        .init(color: Color(red: 0.55, green: 0.40, blue: 0.20).opacity(0.20), location: 1.00),
                    ]),
                    center: CGPoint(x: size.width / 2, y: size.height / 2),
                    startRadius: 0,
                    endRadius: max(size.width, size.height) * 0.65
                )
            )
            // Specks of aged ink
            var rng = SeededRNG(seed: 4242)
            let speckColor = Color(red: 0.42, green: 0.30, blue: 0.18).opacity(0.18)
            for _ in 0..<60 {
                let x = CGFloat(rng.nextUnit()) * size.width
                let y = CGFloat(rng.nextUnit()) * size.height
                let r = 0.5 + CGFloat(rng.nextUnit()) * 1.2
                ctx.fill(
                    Path(ellipseIn: CGRect(x: x - r, y: y - r, width: r * 2, height: r * 2)),
                    with: .color(speckColor)
                )
            }
        }
    }

    // ── Sketch: light cross-hatch grain ─────────────────────────────────
    private func sketchGrain(geo: GeometryProxy) -> some View {
        Canvas { ctx, size in
            let color = Color(red: 0.20, green: 0.20, blue: 0.22).opacity(0.08)
            var rng = SeededRNG(seed: 1337)
            // Short pencil strokes at random positions
            for _ in 0..<140 {
                let x = CGFloat(rng.nextUnit()) * size.width
                let y = CGFloat(rng.nextUnit()) * size.height
                let len = CGFloat(rng.nextUnit()) * 6 + 4
                let angleSel = rng.nextUnit()
                // Pick from a small set of pencil angles
                let angle: Double = angleSel < 0.33 ? .pi / 4
                                  : angleSel < 0.66 ? -.pi / 4
                                  : .pi / 6
                var path = Path()
                path.move(to: CGPoint(x: x, y: y))
                path.addLine(to: CGPoint(x: x + cos(angle) * Double(len),
                                          y: y + sin(angle) * Double(len)))
                ctx.stroke(path, with: .color(color), lineWidth: 0.6)
            }
            // Faint pencil doodles ("Paper" floor): a spiral, a star, a
            // noughts-and-crosses game, a smiley, an arrow, a little cube, a
            // squiggle.  Seeded, so every phone gets the same page; pale
            // enough that pits, coins and the goal stay the loudest things.
            let pencil = Color(red: 0.20, green: 0.20, blue: 0.24).opacity(0.15)
            let cell: CGFloat = 150
            let cols: Int = max(1, Int((size.width / cell).rounded(.up)))
            let rows: Int = max(1, Int((size.height / cell).rounded(.up)))
            var kind: Int = 0
            for row in 0..<rows {
                for col in 0..<cols {
                    let jx: CGFloat = CGFloat(rng.nextUnit())
                    let jy: CGFloat = CGFloat(rng.nextUnit())
                    let turn: Double = (rng.nextUnit() - 0.5) * 0.7
                    let s: CGFloat = 13 + CGFloat(rng.nextUnit()) * 7
                    guard rng.nextUnit() < 0.70 else { continue }      // leave some of the page blank
                    let at = CGPoint(x: (CGFloat(col) + 0.2 + 0.6 * jx) * cell,
                                     y: (CGFloat(row) + 0.2 + 0.6 * jy) * cell)
                    ctx.stroke(Self.paperDoodle(kind, at: at, size: s, turn: turn),
                               with: .color(pencil),
                               style: StrokeStyle(lineWidth: 0.9, lineCap: .round, lineJoin: .round))
                    kind += 1
                }
            }
        }
    }

    /// One pencil doodle, drawn around the origin then turned and moved into
    /// place.  `kind` cycles through seven little drawings.
    private static func paperDoodle(_ kind: Int, at c: CGPoint, size s: CGFloat, turn: Double) -> Path {
        var p = Path()
        switch kind % 7 {
        case 0:     // spiral
            for j in 0...30 {
                let a: Double = Double(j) * 0.42
                let rr: CGFloat = s * CGFloat(j) / 30
                let q = CGPoint(x: CGFloat(cos(a)) * rr, y: CGFloat(sin(a)) * rr)
                if j == 0 { p.move(to: q) } else { p.addLine(to: q) }
            }
        case 1:     // five-point star in one stroke
            for j in 0...5 {
                let a: Double = -Double.pi / 2 + Double(j) * 4.0 * Double.pi / 5.0
                let q = CGPoint(x: CGFloat(cos(a)) * s, y: CGFloat(sin(a)) * s)
                if j == 0 { p.move(to: q) } else { p.addLine(to: q) }
            }
        case 2:     // noughts and crosses
            let third: CGFloat = s * 2 / 3
            for k in 0..<2 {
                let o: CGFloat = -s + third * CGFloat(k + 1)
                p.move(to: CGPoint(x: o, y: -s)); p.addLine(to: CGPoint(x: o, y: s))
                p.move(to: CGPoint(x: -s, y: o)); p.addLine(to: CGPoint(x: s, y: o))
            }
            let m: CGFloat = third * 0.30
            p.move(to: CGPoint(x: -m, y: -m)); p.addLine(to: CGPoint(x: m, y: m))
            p.move(to: CGPoint(x: m, y: -m));  p.addLine(to: CGPoint(x: -m, y: m))
            p.addEllipse(in: CGRect(x: third * 0.5 - m, y: -third - m, width: m * 2, height: m * 2))
        case 3:     // smiley
            p.addEllipse(in: CGRect(x: -s, y: -s, width: s * 2, height: s * 2))
            p.addEllipse(in: CGRect(x: -s * 0.42, y: -s * 0.40, width: s * 0.16, height: s * 0.16))
            p.addEllipse(in: CGRect(x: s * 0.26, y: -s * 0.40, width: s * 0.16, height: s * 0.16))
            p.move(to: CGPoint(x: -s * 0.50, y: s * 0.20))
            p.addQuadCurve(to: CGPoint(x: s * 0.50, y: s * 0.20), control: CGPoint(x: 0, y: s * 0.75))
        case 4:     // arrow
            p.move(to: CGPoint(x: -s, y: s * 0.3))
            p.addQuadCurve(to: CGPoint(x: s, y: -s * 0.2), control: CGPoint(x: 0, y: -s * 0.8))
            p.move(to: CGPoint(x: s * 0.45, y: -s * 0.50))
            p.addLine(to: CGPoint(x: s, y: -s * 0.2))
            p.addLine(to: CGPoint(x: s * 0.55, y: s * 0.20))
        case 5:     // little cube
            let a: CGFloat = s * 0.62
            let d: CGFloat = s * 0.38
            p.addRect(CGRect(x: -a, y: -a + d, width: a * 1.4, height: a * 1.4))
            p.addRect(CGRect(x: -a + d, y: -a, width: a * 1.4, height: a * 1.4))
            let corners: [CGPoint] = [CGPoint(x: -a, y: -a + d), CGPoint(x: a * 0.4, y: -a + d),
                                      CGPoint(x: -a, y: a * 0.4 + d), CGPoint(x: a * 0.4, y: a * 0.4 + d)]
            for q in corners {
                p.move(to: q)
                p.addLine(to: CGPoint(x: q.x + d, y: q.y - d))
            }
        default:    // squiggle
            for j in 0...24 {
                let u: Double = Double(j) / 24.0
                let q = CGPoint(x: -s + s * 2 * CGFloat(u), y: CGFloat(sin(u * Double.pi * 5.0)) * s * 0.35)
                if j == 0 { p.move(to: q) } else { p.addLine(to: q) }
            }
        }
        return p.applying(CGAffineTransform(translationX: c.x, y: c.y).rotated(by: CGFloat(turn)))
    }

    // ── Origami: diagonal fold shadows ──────────────────────────────────
    private func origamiFolds(geo: GeometryProxy) -> some View {
        Canvas { ctx, size in
            let shadow = Color(red: 0.25, green: 0.20, blue: 0.15).opacity(0.10)
            // Two soft diagonal "fold" gradient stripes
            for i in 0...3 {
                let frac = CGFloat(i) * 0.27 - 0.15
                let cx = size.width * frac
                ctx.fill(
                    Path(CGRect(x: cx, y: 0, width: 8, height: size.height * 2)
                            .applying(.init(rotationAngle: .pi / 5))),
                    with: .linearGradient(
                        Gradient(colors: [.clear, shadow, .clear]),
                        startPoint: CGPoint(x: cx, y: 0),
                        endPoint:   CGPoint(x: cx + 8, y: 0)
                    )
                )
            }
            // Subtle simple straight fold lines for clarity
            let fold = Color(red: 0.20, green: 0.16, blue: 0.10).opacity(0.18)
            for i in 1...3 {
                let y = size.height * CGFloat(i) / 4
                var path = Path()
                path.move(to: CGPoint(x: 0, y: y))
                path.addLine(to: CGPoint(x: size.width, y: y - 6))
                ctx.stroke(path, with: .color(fold), lineWidth: 0.6)
            }
        }
    }

    // MARK: Themed Standard floors (static)

    /// Scorched (Fire set) — burnt flagstones.  Irregular stones with wobbly
    /// seams, soot blotches, hairline cracks, and here and there a seam that
    /// glows faintly where the heat shows through; tiny embers and pale ash
    /// flecks reward a close look.  Still, and low in contrast so pits, coins
    /// and the goal stay easy to see.
    private var scorchedFloor: some View {
        Canvas { ctx, size in
            var rng = SeededRNG(seed: 0x5C0_4C4E)
            // Soot: soft dark blotches.
            let sootCount: Int = max(6, Int(size.width * size.height / 14000))
            for _ in 0..<sootCount {
                let x: CGFloat = CGFloat(rng.nextUnit()) * size.width
                let y: CGFloat = CGFloat(rng.nextUnit()) * size.height
                let r: CGFloat = 30 + CGFloat(rng.nextUnit()) * 40
                ctx.fill(Path(ellipseIn: CGRect(x: x - r, y: y - r * 0.7, width: r * 2, height: r * 1.4)),
                         with: .radialGradient(Gradient(colors: [Color.black.opacity(0.11), Color.black.opacity(0)]),
                                               center: CGPoint(x: x, y: y), startRadius: 0, endRadius: r))
            }
            let seam = Color(red: 0.26, green: 0.07, blue: 0.05).opacity(0.38)
            let glow = Color(red: 1.00, green: 0.50, blue: 0.14)
            let hot = Color(red: 1.00, green: 0.86, blue: 0.46)
            var y: CGFloat = 0
            while y < size.height {
                let rowH: CGFloat = 30 + CGFloat(rng.nextUnit()) * 14
                // Horizontal seam, slightly wobbly.
                var hLine = Path()
                hLine.move(to: CGPoint(x: 0, y: y))
                var hx: CGFloat = 0
                while hx < size.width {
                    hx += 40
                    hLine.addLine(to: CGPoint(x: hx, y: y + CGFloat(rng.nextUnit() - 0.5) * 3))
                }
                ctx.stroke(hLine, with: .color(seam), lineWidth: 1.3)
                // Stones of uneven width along the row.
                var x: CGFloat = -CGFloat(rng.nextUnit()) * 30
                while x < size.width {
                    let stoneW: CGFloat = 38 + CGFloat(rng.nextUnit()) * 30
                    x += stoneW
                    var v = Path()
                    v.move(to: CGPoint(x: x, y: y))
                    v.addLine(to: CGPoint(x: x + CGFloat(rng.nextUnit() - 0.5) * 6, y: y + rowH))
                    ctx.stroke(v, with: .color(seam), lineWidth: 1.3)
                    // About one seam in seven glows faintly: heat under the stone.
                    if rng.nextUnit() < 0.14 {
                        ctx.stroke(v, with: .color(glow.opacity(0.10)),
                                   style: StrokeStyle(lineWidth: 3.0, lineCap: .round))
                        ctx.stroke(v, with: .color(hot.opacity(0.16)),
                                   style: StrokeStyle(lineWidth: 0.9, lineCap: .round))
                    }
                    // A hairline crack across some stones.
                    if rng.nextUnit() < 0.22 {
                        let x0: CGFloat = x - stoneW * CGFloat(0.75 - 0.2 * rng.nextUnit())
                        var crack = Path()
                        crack.move(to: CGPoint(x: x0, y: y + rowH * 0.18))
                        crack.addLine(to: CGPoint(x: x0 + stoneW * 0.16, y: y + rowH * 0.46))
                        crack.addLine(to: CGPoint(x: x0 + stoneW * 0.10, y: y + rowH * 0.62))
                        crack.addLine(to: CGPoint(x: x0 + stoneW * 0.30, y: y + rowH * 0.86))
                        ctx.stroke(crack, with: .color(seam.opacity(0.75)),
                                   style: StrokeStyle(lineWidth: 0.7, lineCap: .round, lineJoin: .round))
                    }
                }
                y += rowH
            }
            // Embers: a soft halo and a bright speck.
            // Sparse: a few embers per screen-width, each dimmer than a coin.
            let emberCount: Int = Int(size.width * size.height / 9000)
            for _ in 0..<emberCount {
                let px: CGFloat = CGFloat(rng.nextUnit()) * size.width
                let py: CGFloat = CGFloat(rng.nextUnit()) * size.height
                let r: CGFloat = 0.7 + CGFloat(rng.nextUnit()) * 1.0
                ctx.fill(Path(ellipseIn: CGRect(x: px - 4, y: py - 4, width: 8, height: 8)),
                         with: .radialGradient(Gradient(colors: [glow.opacity(0.10), glow.opacity(0)]),
                                               center: CGPoint(x: px, y: py), startRadius: 0, endRadius: 4))
                ctx.fill(Path(ellipseIn: CGRect(x: px - r, y: py - r, width: r * 2, height: r * 2)),
                         with: .color(hot.opacity(0.38)))
            }
            // Ash flecks: tiny pale dashes.
            let ashCount: Int = Int(size.width * size.height / 9000)
            for _ in 0..<ashCount {
                let px: CGFloat = CGFloat(rng.nextUnit()) * size.width
                let py: CGFloat = CGFloat(rng.nextUnit()) * size.height
                var a = Path()
                a.move(to: CGPoint(x: px, y: py))
                a.addLine(to: CGPoint(x: px + 2.5, y: py + CGFloat(rng.nextUnit() - 0.5) * 2))
                ctx.stroke(a, with: .color(Color(white: 0.88).opacity(0.16)), lineWidth: 0.8)
            }
        }
    }

    /// Shallows (Water set) — the still part: the sandy bottom seen through
    /// clear water.  Pale sand ripples, a scatter of smooth pebbles and now
    /// and then a tiny shell or starfish.  The moving light on top of it is
    /// `FloorOverlayView`'s shallows overlay.  Low contrast throughout.
    private var shallowsFloor: some View {
        Canvas { ctx, size in
            var rng = SeededRNG(seed: 0x5A11_0035)
            // Sand ripples: short pale arcs lying across the bottom.
            let rippleCount: Int = max(8, Int(size.width * size.height / 8000))
            for _ in 0..<rippleCount {
                let x: CGFloat = CGFloat(rng.nextUnit()) * size.width
                let y: CGFloat = CGFloat(rng.nextUnit()) * size.height
                let len: CGFloat = 26 + CGFloat(rng.nextUnit()) * 30
                let bow: CGFloat = 3 + CGFloat(rng.nextUnit()) * 4
                var arc = Path()
                arc.move(to: CGPoint(x: x - len / 2, y: y))
                arc.addQuadCurve(to: CGPoint(x: x + len / 2, y: y), control: CGPoint(x: x, y: y - bow))
                ctx.stroke(arc, with: .color(Color(red: 0.98, green: 0.96, blue: 0.84).opacity(0.20)),
                           style: StrokeStyle(lineWidth: 1.4, lineCap: .round))
                ctx.stroke(arc.offsetBy(dx: 0, dy: 2),
                           with: .color(Color(red: 0.06, green: 0.26, blue: 0.48).opacity(0.10)),
                           style: StrokeStyle(lineWidth: 1.0, lineCap: .round))
            }
            // Pebbles: small smooth ovals in sand and slate tones.
            let pebbleCount: Int = Int(size.width * size.height / 9000)
            for _ in 0..<pebbleCount {
                let x: CGFloat = CGFloat(rng.nextUnit()) * size.width
                let y: CGFloat = CGFloat(rng.nextUnit()) * size.height
                let w: CGFloat = 3 + CGFloat(rng.nextUnit()) * 4
                let h: CGFloat = w * CGFloat(0.60 + 0.25 * rng.nextUnit())
                let sandy: Bool = rng.nextUnit() < 0.5
                let col: Color = sandy ? Color(red: 0.92, green: 0.86, blue: 0.68) : Color(red: 0.24, green: 0.38, blue: 0.52)
                ctx.fill(Path(ellipseIn: CGRect(x: x - w / 2, y: y - h / 2, width: w, height: h)),
                         with: .color(col.opacity(0.30)))
            }
            // A few starfish and shells.
            let treasureCount: Int = max(2, Int(size.width * size.height / 60000))
            for k in 0..<treasureCount {
                let x: CGFloat = CGFloat(rng.nextUnit()) * size.width
                let y: CGFloat = CGFloat(rng.nextUnit()) * size.height
                let turn: Double = rng.nextUnit() * Double.pi * 2
                if k % 2 == 0 {
                    // Starfish: five soft arms.
                    var star = Path()
                    for j in 0..<10 {
                        let a: Double = turn + Double(j) / 10 * Double.pi * 2
                        let rr: CGFloat = j % 2 == 0 ? 6.5 : 2.6
                        let p = CGPoint(x: x + CGFloat(cos(a)) * rr, y: y + CGFloat(sin(a)) * rr)
                        if j == 0 { star.move(to: p) } else { star.addLine(to: p) }
                    }
                    star.closeSubpath()
                    ctx.fill(star, with: .color(Color(red: 1.00, green: 0.62, blue: 0.46).opacity(0.34)))
                } else {
                    // Shell: a small fan with ribs.
                    for j in 0..<5 {
                        let a: Double = turn + (Double(j) - 2) * 0.28
                        var ribLine = Path()
                        ribLine.move(to: CGPoint(x: x, y: y))
                        ribLine.addLine(to: CGPoint(x: x + CGFloat(cos(a)) * 6, y: y + CGFloat(sin(a)) * 6))
                        ctx.stroke(ribLine, with: .color(Color(red: 1.0, green: 0.95, blue: 0.86).opacity(0.38)),
                                   style: StrokeStyle(lineWidth: 1.3, lineCap: .round))
                    }
                }
            }
        }
    }

    /// Meadow — short grass blades with small white and yellow flowers.
    private var meadowFloor: some View {
        Canvas { ctx, size in
            var rng = SeededRNG(seed: 0x4D_EAD0)
            let blade = Color(red: 0.38, green: 0.62, blue: 0.30).opacity(0.30)
            let bladeLight = Color(red: 0.92, green: 0.98, blue: 0.86).opacity(0.35)
            let count = Int(size.width * size.height / 260)
            for _ in 0..<count {
                let x = CGFloat(rng.nextUnit()) * size.width
                let y = CGFloat(rng.nextUnit()) * size.height
                let lean = CGFloat(rng.nextUnit() - 0.5) * 3
                let h = 3 + CGFloat(rng.nextUnit()) * 3
                var p = Path()
                p.move(to: CGPoint(x: x, y: y))
                p.addLine(to: CGPoint(x: x + lean, y: y - h))
                let light: Bool = rng.nextUnit() >= 0.75
                ctx.stroke(p, with: .color(light ? bladeLight : blade), lineWidth: 0.9)
            }
            let flowers = max(6, Int(size.width * size.height / 5200))
            for _ in 0..<flowers {
                let x = CGFloat(rng.nextUnit()) * size.width
                let y = CGFloat(rng.nextUnit()) * size.height
                let yellow: Bool = rng.nextUnit() < 0.4
                let petal: Color = (yellow ? Color(red: 1.0, green: 0.86, blue: 0.30) : Color.white).opacity(0.75)
                for k in 0..<5 {
                    let a: Double = Double(k) / 5.0 * 2.0 * Double.pi
                    let px: CGFloat = x + CGFloat(cos(a)) * 1.8
                    let py: CGFloat = y + CGFloat(sin(a)) * 1.8
                    ctx.fill(Path(ellipseIn: CGRect(x: px - 1.2, y: py - 1.2, width: 2.4, height: 2.4)),
                             with: .color(petal))
                }
                ctx.fill(Path(ellipseIn: CGRect(x: x - 0.9, y: y - 0.9, width: 1.8, height: 1.8)),
                         with: .color(Color(red: 0.95, green: 0.70, blue: 0.15).opacity(0.85)))
            }
        }
    }

    /// Ember (Lava Flow) — cooled basalt crust: dark plates, each a slightly
    /// different shade with a few pores and rope-like cooling ripples, split
    /// by fissures.  Open fissures glow orange; the rest are hairline cracks.
    /// The slow glow beneath them comes from FloorOverlayView, which uses the
    /// same geometry (EmberFloorArt).  Still: drawn once, no clock.
    private var emberFloor: some View {
        Canvas { ctx, size in
            let cell: CGFloat = EmberFloorArt.cell
            let cols: Int = Int(size.width / cell) + 2
            let rows: Int = Int(size.height / cell) + 2

            // Plates.
            for j in 0..<rows {
                for i in 0..<cols {
                    let a = EmberFloorArt.vertex(i, j)
                    let b = EmberFloorArt.vertex(i + 1, j)
                    let c = EmberFloorArt.vertex(i + 1, j + 1)
                    let d = EmberFloorArt.vertex(i, j + 1)
                    var plate = Path()
                    plate.addLines([a, b, c, d])
                    plate.closeSubpath()
                    let shade: Double = EmberFloorArt.hash(i, j, 11)
                    ctx.fill(plate, with: .color(Color.white.opacity(0.012 + 0.045 * shade)))
                    let mx: CGFloat = (a.x + b.x + c.x + d.x) / 4
                    let my: CGFloat = (a.y + b.y + c.y + d.y) / 4
                    // Rope-like cooling ripples on some plates.
                    if EmberFloorArt.hash(i, j, 13) < 0.30 {
                        for k in 0..<3 {
                            let rr: CGFloat = cell * (0.14 + 0.07 * CGFloat(k))
                            var arc = Path()
                            arc.addArc(center: CGPoint(x: mx, y: my + cell * 0.10), radius: rr,
                                       startAngle: .degrees(200), endAngle: .degrees(340), clockwise: false)
                            ctx.stroke(arc, with: .color(Color.white.opacity(0.055)), lineWidth: 0.8)
                        }
                    }
                    // Pores.
                    for k in 0..<4 {
                        let px: CGFloat = mx + CGFloat(EmberFloorArt.hash(i, j, 20 + k) - 0.5) * cell * 0.6
                        let py: CGFloat = my + CGFloat(EmberFloorArt.hash(i, j, 30 + k) - 0.5) * cell * 0.6
                        let pr: CGFloat = 0.6 + CGFloat(EmberFloorArt.hash(i, j, 40 + k)) * 0.9
                        ctx.fill(Path(ellipseIn: CGRect(x: px - pr, y: py - pr, width: pr * 2, height: pr * 2)),
                                 with: .color(Color.black.opacity(0.35)))
                    }
                }
            }

            // Fissures (glowing) and hairline cracks along the plate edges.
            let deep = Color(red: 0.62, green: 0.08, blue: 0.02)
            let lava = Color(red: 1.00, green: 0.42, blue: 0.08)
            let core = Color(red: 1.00, green: 0.86, blue: 0.42)
            for j in 0...rows {
                for i in 0...cols {
                    let a = EmberFloorArt.vertex(i, j)
                    for dir in 0..<2 {
                        let b: CGPoint = dir == 0 ? EmberFloorArt.vertex(i + 1, j) : EmberFloorArt.vertex(i, j + 1)
                        let len: CGFloat = max(0.001, hypot(b.x - a.x, b.y - a.y))
                        let nx: CGFloat = -(b.y - a.y) / len
                        let ny: CGFloat = (b.x - a.x) / len
                        let bend: CGFloat = CGFloat(EmberFloorArt.hash(i, j, 50 + dir) - 0.5) * cell * 0.14
                        let m1 = CGPoint(x: a.x + (b.x - a.x) * 0.38 + nx * bend,
                                         y: a.y + (b.y - a.y) * 0.38 + ny * bend)
                        let m2 = CGPoint(x: a.x + (b.x - a.x) * 0.70 - nx * bend * 0.6,
                                         y: a.y + (b.y - a.y) * 0.70 - ny * bend * 0.6)
                        var seg = Path()
                        seg.addLines([a, m1, m2, b])
                        let joined = StrokeStyle(lineWidth: 1, lineCap: .round, lineJoin: .round)
                        if EmberFloorArt.open(i, j, dir) {
                            var wide = joined
                            wide.lineWidth = 4.5
                            // Dull, cooling glow: clearly dimmer than a coin or
                            // the rim of the Evil pit (quality standard R7).
                            ctx.stroke(seg, with: .color(deep.opacity(0.36)), style: wide)
                            var mid = joined
                            mid.lineWidth = 1.4
                            ctx.stroke(seg, with: .color(lava.opacity(0.34)), style: mid)
                            var thin = joined
                            thin.lineWidth = 0.6
                            ctx.stroke(seg, with: .color(core.opacity(0.16)), style: thin)
                        } else {
                            ctx.stroke(seg, with: .color(Color.black.opacity(0.45)), style: joined)
                        }
                    }
                }
            }
        }
    }

    /// Blueprint — white grid (minor and major lines) plus a few faint
    /// drafting marks: a dimension line with end ticks and a compass arc.
    private var blueprintFloor: some View {
        Canvas { ctx, size in
            let minor = Color.white.opacity(0.10)
            let major = Color.white.opacity(0.20)
            let step: CGFloat = 22
            var i = 0
            var x: CGFloat = 0
            while x <= size.width {
                var p = Path()
                p.move(to: CGPoint(x: x, y: 0))
                p.addLine(to: CGPoint(x: x, y: size.height))
                let isMajor: Bool = i % 4 == 0
                ctx.stroke(p, with: .color(isMajor ? major : minor), lineWidth: isMajor ? 0.8 : 0.5)
                x += step
                i += 1
            }
            i = 0
            var y: CGFloat = 0
            while y <= size.height {
                var p = Path()
                p.move(to: CGPoint(x: 0, y: y))
                p.addLine(to: CGPoint(x: size.width, y: y))
                let isMajor: Bool = i % 4 == 0
                ctx.stroke(p, with: .color(isMajor ? major : minor), lineWidth: isMajor ? 0.8 : 0.5)
                y += step
                i += 1
            }
            let mark = Color.white.opacity(0.28)
            // Dimension line with end ticks.
            let dy: CGFloat = size.height * 0.18
            let x0: CGFloat = size.width * 0.12
            let x1: CGFloat = size.width * 0.52
            var d = Path()
            d.move(to: CGPoint(x: x0, y: dy))
            d.addLine(to: CGPoint(x: x1, y: dy))
            d.move(to: CGPoint(x: x0, y: dy - 5))
            d.addLine(to: CGPoint(x: x0, y: dy + 5))
            d.move(to: CGPoint(x: x1, y: dy - 5))
            d.addLine(to: CGPoint(x: x1, y: dy + 5))
            ctx.stroke(d, with: .color(mark), lineWidth: 0.7)
            // Compass arc with a center cross.
            let c = CGPoint(x: size.width * 0.74, y: size.height * 0.72)
            var a = Path()
            a.addArc(center: c, radius: min(size.width, size.height) * 0.16,
                     startAngle: .degrees(200), endAngle: .degrees(340), clockwise: false)
            a.move(to: CGPoint(x: c.x - 4, y: c.y))
            a.addLine(to: CGPoint(x: c.x + 4, y: c.y))
            a.move(to: CGPoint(x: c.x, y: c.y - 4))
            a.addLine(to: CGPoint(x: c.x, y: c.y + 4))
            ctx.stroke(a, with: .color(mark), style: StrokeStyle(lineWidth: 0.7, dash: [4, 3]))
        }
    }

    /// Velvet — soft diagonal sheen bands, like crushed velvet.
    private var velvetFloor: some View {
        Canvas { ctx, size in
            let span: CGFloat = size.width + size.height
            let slant: CGFloat = size.height * 0.6
            var k: CGFloat = -size.height
            var rng = SeededRNG(seed: 0x7E1_7E7)
            while k < span {
                let w: CGFloat = 26 + CGFloat(rng.nextUnit()) * 40
                var p = Path()
                p.move(to: CGPoint(x: k, y: 0))
                p.addLine(to: CGPoint(x: k + w, y: 0))
                p.addLine(to: CGPoint(x: k + w + slant, y: size.height))
                p.addLine(to: CGPoint(x: k + slant, y: size.height))
                p.closeSubpath()
                let light: Bool = rng.nextUnit() < 0.5
                let tone: Color = light ? Color.white.opacity(0.07) : Color.black.opacity(0.10)
                ctx.fill(p, with: .linearGradient(
                    Gradient(colors: [.clear, tone, .clear]),
                    startPoint: CGPoint(x: k, y: 0), endPoint: CGPoint(x: k + w, y: 0)))
                k += w * 0.8
            }
        }
    }

    /// Sunset — wide soft bands from gold to orange to pink, top to bottom.
    private var sunsetFloor: some View {
        LinearGradient(stops: [
            .init(color: Color(red: 1.00, green: 0.80, blue: 0.36).opacity(0.55), location: 0.0),
            .init(color: .clear, location: 0.42),
            .init(color: Color(red: 0.98, green: 0.48, blue: 0.52).opacity(0.50), location: 1.0),
        ], startPoint: .top, endPoint: .bottom)
    }

    /// Grove (Citrus set) — bright beach sand in dappled grove shade: soft
    /// leaf shadows, pale sun flecks, faint wind ripples and, here and there,
    /// a tiny fallen orange blossom or leaf.  Static and low contrast.
    private var groveFloor: some View {
        Canvas { ctx, size in
            var rng = SeededRNG(seed: 0x6120_7E01)
            // Wind ripples in the sand.
            var y: CGFloat = 18
            while y < size.height {
                var w = Path()
                var x: CGFloat = 0
                let ph: Double = rng.nextUnit() * 6.28
                w.move(to: CGPoint(x: 0, y: y))
                while x <= size.width {
                    x += 12
                    w.addLine(to: CGPoint(x: x, y: y + CGFloat(sin(Double(x) / 34 + ph)) * 2.2))
                }
                ctx.stroke(w, with: .color(Color(red: 0.72, green: 0.58, blue: 0.34).opacity(0.14)), lineWidth: 1)
                y += 30 + CGFloat(rng.nextUnit()) * 10
            }
            // Leaf shadows: clusters of pointed leaf shapes, soft and cool.
            let shade = Color(red: 0.30, green: 0.36, blue: 0.20).opacity(0.11)
            let clusters = max(5, Int(size.width * size.height / 16000))
            for _ in 0..<clusters {
                let cx: CGFloat = CGFloat(rng.nextUnit()) * size.width
                let cy: CGFloat = CGFloat(rng.nextUnit()) * size.height
                let base: Double = rng.nextUnit() * 6.28
                for k in 0..<5 {
                    let a: Double = base + Double(k) * 1.15 + rng.nextUnit() * 0.4
                    let len: CGFloat = 20 + CGFloat(rng.nextUnit()) * 14
                    let wid: CGFloat = len * 0.30
                    let ox: CGFloat = cx + CGFloat(cos(a)) * 8
                    let oy: CGFloat = cy + CGFloat(sin(a)) * 8
                    let tip = CGPoint(x: ox + CGFloat(cos(a)) * len, y: oy + CGFloat(sin(a)) * len)
                    let mid = CGPoint(x: (ox + tip.x) / 2, y: (oy + tip.y) / 2)
                    let nx: CGFloat = CGFloat(-sin(a)) * wid
                    let ny: CGFloat = CGFloat(cos(a)) * wid
                    var leaf = Path()
                    leaf.move(to: CGPoint(x: ox, y: oy))
                    leaf.addQuadCurve(to: tip, control: CGPoint(x: mid.x + nx, y: mid.y + ny))
                    leaf.addQuadCurve(to: CGPoint(x: ox, y: oy), control: CGPoint(x: mid.x - nx, y: mid.y - ny))
                    ctx.fill(leaf, with: .color(shade))
                }
            }
            // Sun flecks between the leaves.
            let flecks = max(6, Int(size.width * size.height / 12000))
            for _ in 0..<flecks {
                let x: CGFloat = CGFloat(rng.nextUnit()) * size.width
                let fy: CGFloat = CGFloat(rng.nextUnit()) * size.height
                let r: CGFloat = 10 + CGFloat(rng.nextUnit()) * 12
                ctx.fill(Path(ellipseIn: CGRect(x: x - r, y: fy - r * 0.7, width: r * 2, height: r * 1.4)),
                         with: .radialGradient(Gradient(colors: [Color.white.opacity(0.20), Color.white.opacity(0)]),
                                               center: CGPoint(x: x, y: fy), startRadius: 0, endRadius: r))
            }
            // Fallen orange blossoms (five white petals, yellow heart) and a few leaves.
            let blossoms = max(4, Int(size.width * size.height / 22000))
            for i in 0..<blossoms {
                let x: CGFloat = CGFloat(rng.nextUnit()) * size.width
                let by: CGFloat = CGFloat(rng.nextUnit()) * size.height
                if i % 3 == 2 {
                    let a: Double = rng.nextUnit() * 6.28
                    let len: CGFloat = 7
                    let tip = CGPoint(x: x + CGFloat(cos(a)) * len, y: by + CGFloat(sin(a)) * len)
                    let nx: CGFloat = CGFloat(-sin(a)) * 2.2
                    let ny: CGFloat = CGFloat(cos(a)) * 2.2
                    var leaf = Path()
                    leaf.move(to: CGPoint(x: x, y: by))
                    leaf.addQuadCurve(to: tip, control: CGPoint(x: (x + tip.x) / 2 + nx, y: (by + tip.y) / 2 + ny))
                    leaf.addQuadCurve(to: CGPoint(x: x, y: by), control: CGPoint(x: (x + tip.x) / 2 - nx, y: (by + tip.y) / 2 - ny))
                    ctx.fill(leaf, with: .color(Color(red: 0.36, green: 0.58, blue: 0.22).opacity(0.42)))
                    continue
                }
                let rot: Double = rng.nextUnit() * 6.28
                for k in 0..<5 {
                    let a: Double = rot + Double(k) / 5 * 6.2832
                    let px: CGFloat = x + CGFloat(cos(a)) * 2.6
                    let py: CGFloat = by + CGFloat(sin(a)) * 2.6
                    ctx.fill(Path(ellipseIn: CGRect(x: px - 1.7, y: py - 1.7, width: 3.4, height: 3.4)),
                             with: .color(Color.white.opacity(0.72)))
                }
                ctx.fill(Path(ellipseIn: CGRect(x: x - 1.1, y: by - 1.1, width: 2.2, height: 2.2)),
                         with: .color(Color(red: 0.98, green: 0.76, blue: 0.20).opacity(0.85)))
            }
        }
    }

    /// Gold Leaf (Midas set) — burnished gold-leaf tiles: fine seams, each
    /// tile a touch lighter or darker, hammered dimples, and a small stamped
    /// laurel ring on a few tiles.  Kept darker than a coin so coins and the
    /// ball stay bright against it.  Static and low contrast.
    private var goldLeafFloor: some View {
        Canvas { ctx, size in
            var rng = SeededRNG(seed: 0x601D_1EAF)
            let tile: CGFloat = 46
            let seam = Color(red: 0.30, green: 0.20, blue: 0.04).opacity(0.34)
            let lip = Color(red: 1.0, green: 0.90, blue: 0.56).opacity(0.16)
            var row = 0
            var y: CGFloat = 0
            while y < size.height {
                var x: CGFloat = (row % 2 == 0) ? 0 : -tile / 2
                while x < size.width {
                    let r = CGRect(x: x, y: y, width: tile, height: tile)
                    let v: Double = rng.nextUnit()
                    let tone: Color = v < 0.5 ? Color.white.opacity(0.07 * (0.5 - v) * 2)
                                              : Color.black.opacity(0.08 * (v - 0.5) * 2)
                    ctx.fill(Path(r), with: .color(tone))
                    // Hammered dimples (two per tile, faint).
                    for _ in 0..<2 {
                        let dx: CGFloat = x + 6 + CGFloat(rng.nextUnit()) * (tile - 12)
                        let dy: CGFloat = y + 6 + CGFloat(rng.nextUnit()) * (tile - 12)
                        let dr: CGFloat = 2.5 + CGFloat(rng.nextUnit()) * 2.5
                        ctx.fill(Path(ellipseIn: CGRect(x: dx - dr, y: dy - dr, width: dr * 2, height: dr * 2)),
                                 with: .radialGradient(Gradient(colors: [Color(red: 1.0, green: 0.92, blue: 0.62).opacity(0.11),
                                                                         Color.clear]),
                                                       center: CGPoint(x: dx - dr * 0.3, y: dy - dr * 0.3),
                                                       startRadius: 0, endRadius: dr))
                    }
                    // A stamped laurel ring on about one tile in six.
                    if rng.nextUnit() < 0.17 {
                        let c = CGPoint(x: r.midX, y: r.midY)
                        let rr: CGFloat = tile * 0.24
                        ctx.stroke(Path(ellipseIn: CGRect(x: c.x - rr, y: c.y - rr, width: rr * 2, height: rr * 2)),
                                   with: .color(Color(red: 0.34, green: 0.22, blue: 0.04).opacity(0.22)),
                                   style: StrokeStyle(lineWidth: 2.2, lineCap: .round, dash: [3.2, 3.0]))
                        ctx.stroke(Path(ellipseIn: CGRect(x: c.x - rr * 0.45, y: c.y - rr * 0.45, width: rr * 0.9, height: rr * 0.9)),
                                   with: .color(Color(red: 1.0, green: 0.90, blue: 0.56).opacity(0.18)), lineWidth: 1)
                    }
                    // Seams: dark groove with a thin bright lip beside it.
                    var g = Path()
                    g.move(to: CGPoint(x: r.minX, y: r.maxY))
                    g.addLine(to: CGPoint(x: r.minX, y: r.minY))
                    g.addLine(to: CGPoint(x: r.maxX, y: r.minY))
                    ctx.stroke(g, with: .color(seam), lineWidth: 1.1)
                    var l = Path()
                    l.move(to: CGPoint(x: r.minX + 1.2, y: r.maxY))
                    l.addLine(to: CGPoint(x: r.minX + 1.2, y: r.minY + 1.2))
                    l.addLine(to: CGPoint(x: r.maxX, y: r.minY + 1.2))
                    ctx.stroke(l, with: .color(lip), lineWidth: 0.7)
                    x += tile
                }
                y += tile
                row += 1
            }
        }
    }

    /// Mirage — faint wavy heat-haze lines across the sand.
    private var mirageFloor: some View {
        Canvas { ctx, size in
            var rng = SeededRNG(seed: 0x313A_6E)
            let lines: Int = max(6, Int(size.height / 34))
            for n in 0..<lines {
                let y0: CGFloat = (CGFloat(n) + 0.5) / CGFloat(lines) * size.height
                let amp: CGFloat = 2 + CGFloat(rng.nextUnit()) * 2.5
                let freq: Double = 0.025 + rng.nextUnit() * 0.02
                let phase: Double = rng.nextUnit() * 6.28
                var p = Path()
                p.move(to: CGPoint(x: 0, y: y0 + amp * CGFloat(sin(phase))))
                var x: CGFloat = 6
                while x <= size.width + 6 {
                    let yy: CGFloat = y0 + amp * CGFloat(sin(Double(x) * freq + phase))
                    p.addLine(to: CGPoint(x: x, y: yy))
                    x += 6
                }
                ctx.stroke(p, with: .color(Color.white.opacity(0.16)), lineWidth: 1.2)
            }
        }
    }

    // — Quality round: Winter —
    /// Snowfield (Winter; id `twilight`) — deep snow at blue hour: long soft
    /// drifts with a lit crest and a blue shadow, a scatter of ice sparkles,
    /// a few fallen snowflakes, and one or two lines of small bird tracks
    /// crossing the field.  Static and low-contrast, so pits, coins and the
    /// goal stay clear.
    private var snowfieldFloor: some View {
        Canvas { ctx, size in
            var rng = SeededRNG(seed: 0x5A0F_1E1D)
            let area: CGFloat = size.width * size.height
            // Drifts.
            for _ in 0..<max(6, Int(area / 9000)) {
                let x: CGFloat = CGFloat(rng.nextUnit()) * size.width
                let y: CGFloat = CGFloat(rng.nextUnit()) * size.height
                let rx: CGFloat = 30 + CGFloat(rng.nextUnit()) * 44
                let ry: CGFloat = 6 + CGFloat(rng.nextUnit()) * 7
                ctx.fill(Path(ellipseIn: CGRect(x: x - rx, y: y - ry + 3, width: rx * 2, height: ry * 2)),
                         with: .radialGradient(Gradient(colors: [Color(red: 0.50, green: 0.58, blue: 0.86).opacity(0.14), .clear]),
                                               center: CGPoint(x: x, y: y + 3), startRadius: 0, endRadius: rx))
                ctx.fill(Path(ellipseIn: CGRect(x: x - rx * 0.9, y: y - ry, width: rx * 1.8, height: ry * 1.2)),
                         with: .radialGradient(Gradient(colors: [Color.white.opacity(0.34), .clear]),
                                               center: CGPoint(x: x, y: y - ry * 0.4), startRadius: 0, endRadius: rx * 0.9))
            }
            // Bird tracks: a line of small three-toed prints.
            for _ in 0..<max(1, Int(area / 70000)) {
                var px: CGFloat = CGFloat(rng.nextUnit()) * size.width
                var py: CGFloat = CGFloat(rng.nextUnit()) * size.height
                let heading: Double = rng.nextUnit() * 2.0 * Double.pi
                let ink = Color(red: 0.44, green: 0.50, blue: 0.76).opacity(0.34)
                for step in 0..<11 {
                    let wob: Double = heading + (rng.nextUnit() - 0.5) * 0.3
                    let side: CGFloat = step % 2 == 0 ? 2.2 : -2.2
                    let fx: CGFloat = px + CGFloat(cos(wob + Double.pi / 2.0)) * side
                    let fy: CGFloat = py + CGFloat(sin(wob + Double.pi / 2.0)) * side
                    var track = Path()
                    for toe in [-0.5, 0.0, 0.5] {
                        track.move(to: CGPoint(x: fx, y: fy))
                        track.addLine(to: CGPoint(x: fx + CGFloat(cos(wob + toe)) * 3.2, y: fy + CGFloat(sin(wob + toe)) * 3.2))
                    }
                    ctx.stroke(track, with: .color(ink), style: StrokeStyle(lineWidth: 0.8, lineCap: .round))
                    px += CGFloat(cos(wob)) * 11
                    py += CGFloat(sin(wob)) * 11
                }
            }
            // Fallen snowflakes.
            for _ in 0..<max(4, Int(area / 15000)) {
                let x: CGFloat = CGFloat(rng.nextUnit()) * size.width
                let y: CGFloat = CGFloat(rng.nextUnit()) * size.height
                let r: CGFloat = 2.2 + CGFloat(rng.nextUnit()) * 1.6
                let turn: Double = rng.nextUnit()
                var flake = Path()
                for arm in 0..<3 {
                    let a: Double = Double(arm) / 3.0 * Double.pi + turn
                    flake.move(to: CGPoint(x: x - CGFloat(cos(a)) * r, y: y - CGFloat(sin(a)) * r))
                    flake.addLine(to: CGPoint(x: x + CGFloat(cos(a)) * r, y: y + CGFloat(sin(a)) * r))
                }
                ctx.stroke(flake, with: .color(Color(red: 0.52, green: 0.62, blue: 0.90).opacity(0.42)),
                           style: StrokeStyle(lineWidth: 0.7, lineCap: .round))
            }
            // Ice sparkles.
            for _ in 0..<Int(area / 1500) {
                let x: CGFloat = CGFloat(rng.nextUnit()) * size.width
                let y: CGFloat = CGFloat(rng.nextUnit()) * size.height
                let r: CGFloat = 0.5 + CGFloat(rng.nextUnit()) * 0.6
                ctx.fill(Path(ellipseIn: CGRect(x: x - r, y: y - r, width: r * 2, height: r * 2)),
                         with: .color(Color.white.opacity(0.85)))
            }
        }
    }

    /// Desert (Ancient Temple) — the dry court of a buried temple.  The
    /// ground is sun-cracked earth: a net of fine cracks around uneven
    /// plates, kept faint.  Soft drifts of wind-blown sand lie over parts of
    /// it, each with a few ripple lines, and where sand lies the cracks are
    /// covered.  A few temple flagstones show half-buried, each with a worn
    /// carved relief (a border groove, then a stepped fret, a row of chisel
    /// notches or nested lozenges — part of it lost under sand).  A sparse
    /// scatter of pebbles.  Quiet on purpose: every mark is far dimmer than
    /// a pit rim or a coin.  Still: one Canvas, seeded, no clock.
    private var desertFloor: some View {
        Canvas { ctx, size in
            let w: CGFloat = size.width, h: CGFloat = size.height
            guard w > 4, h > 4 else { return }
            var rng = SeededRNG(seed: 0xDE5E_27C4)
            let crackColor = Color(red: 0.44, green: 0.30, blue: 0.14)
            let stone = Color(red: 0.74, green: 0.60, blue: 0.40)
            let cut = Color(red: 0.46, green: 0.32, blue: 0.15)
            let sand = Color(red: 0.97, green: 0.88, blue: 0.66)

            // 1. Sun-cracked earth: a jittered, staggered grid of plate
            //    corners; cracks join neighbors, so the plates are uneven.
            let cell: CGFloat = 46
            let cols: Int = Int(w / cell) + 2
            let rows: Int = Int(h / cell) + 2
            var pts: [[CGPoint]] = []
            pts.reserveCapacity(rows + 1)
            for j in 0...rows {
                var row: [CGPoint] = []
                row.reserveCapacity(cols + 1)
                let stagger: CGFloat = j % 2 == 0 ? 0 : cell * 0.5
                for i in 0...cols {
                    let jx: CGFloat = CGFloat(rng.nextUnit() - 0.5) * cell * 0.62
                    let jy: CGFloat = CGFloat(rng.nextUnit() - 0.5) * cell * 0.62
                    row.append(CGPoint(x: CGFloat(i) * cell - cell * 0.5 + stagger + jx,
                                       y: CGFloat(j) * cell - cell * 0.5 + jy))
                }
                pts.append(row)
            }
            var cracks = Path()
            var hair = Path()
            for j in 0...rows {
                for i in 0...cols {
                    let p: CGPoint = pts[j][i]
                    if i < cols {
                        // A crack bends once on its way to the next corner.
                        let q: CGPoint = pts[j][i + 1]
                        let mx: CGFloat = (p.x + q.x) / 2 + CGFloat(rng.nextUnit() - 0.5) * 7
                        let my: CGFloat = (p.y + q.y) / 2 + CGFloat(rng.nextUnit() - 0.5) * 7
                        cracks.move(to: p)
                        cracks.addLine(to: CGPoint(x: mx, y: my))
                        cracks.addLine(to: q)
                    }
                    if j < rows {
                        let q: CGPoint = pts[j + 1][i]
                        let mx: CGFloat = (p.x + q.x) / 2 + CGFloat(rng.nextUnit() - 0.5) * 7
                        let my: CGFloat = (p.y + q.y) / 2 + CGFloat(rng.nextUnit() - 0.5) * 7
                        cracks.move(to: p)
                        cracks.addLine(to: CGPoint(x: mx, y: my))
                        cracks.addLine(to: q)
                    }
                    // A short hairline running into about half the plates.
                    if rng.nextUnit() < 0.5 {
                        let a: Double = rng.nextUnit() * Double.pi * 2
                        let len: CGFloat = 7 + CGFloat(rng.nextUnit()) * 9
                        hair.move(to: p)
                        hair.addLine(to: CGPoint(x: p.x + CGFloat(cos(a)) * len, y: p.y + CGFloat(sin(a)) * len))
                    }
                }
            }
            let crackStyle = StrokeStyle(lineWidth: 0.9, lineCap: .round, lineJoin: .round)
            // A pale lip beside each crack, then the crack itself.
            ctx.stroke(cracks.offsetBy(dx: 0.7, dy: 0.8), with: .color(Color.white.opacity(0.10)), style: crackStyle)
            ctx.stroke(cracks, with: .color(crackColor.opacity(0.20)), style: crackStyle)
            ctx.stroke(hair, with: .color(crackColor.opacity(0.13)),
                       style: StrokeStyle(lineWidth: 0.6, lineCap: .round))

            // 2. Half-buried temple flagstones with a worn carved relief.
            let slabs: Int = max(3, Int(w * h / 42000))
            for _ in 0..<slabs {
                let x: CGFloat = CGFloat(rng.nextUnit()) * w
                let y: CGFloat = CGFloat(rng.nextUnit()) * h
                let hw: CGFloat = 20 + CGFloat(rng.nextUnit()) * 10
                let hh: CGFloat = 14 + CGFloat(rng.nextUnit()) * 7
                let turn: Double = (rng.nextUnit() - 0.5) * 0.36
                let relief: Int = Int(rng.nextUnit() * 2.999)
                let buryLeft: Bool = rng.nextUnit() < 0.5
                let buryTop: Bool = rng.nextUnit() < 0.5
                var sctx = ctx
                sctx.translateBy(x: x, y: y)
                sctx.rotate(by: .radians(turn))
                let rect = CGRect(x: -hw, y: -hh, width: hw * 2, height: hh * 2)
                let slab = Path(roundedRect: rect, cornerRadius: 2.5)
                sctx.fill(slab.offsetBy(dx: 1.0, dy: 1.3), with: .color(cut.opacity(0.14)))
                sctx.fill(slab, with: .color(stone.opacity(0.46)))
                sctx.stroke(slab, with: .color(Color.white.opacity(0.18)), lineWidth: 0.7)
                // Carving: always a border groove; then one worn motif.
                var carve = Path()
                carve.addRoundedRect(in: rect.insetBy(dx: 3.5, dy: 3.5), cornerSize: CGSize(width: 1.5, height: 1.5))
                switch relief {
                case 0:   // stepped fret along the middle
                    let step: CGFloat = 5
                    var fx: CGFloat = -hw + 8
                    var up: Bool = true
                    carve.move(to: CGPoint(x: fx, y: 2.5))
                    while fx + step <= hw - 8 {
                        let fy: CGFloat = up ? -2.5 : 2.5
                        carve.addLine(to: CGPoint(x: fx, y: fy))
                        carve.addLine(to: CGPoint(x: fx + step, y: fy))
                        fx += step
                        up.toggle()
                    }
                case 1:   // a row of chisel notches
                    var nx: CGFloat = -hw + 9
                    while nx <= hw - 9 {
                        carve.move(to: CGPoint(x: nx, y: -3))
                        carve.addLine(to: CGPoint(x: nx + 2.5, y: 3))
                        nx += 6
                    }
                default:  // two nested lozenges
                    for k in 0..<2 {
                        let s: CGFloat = 1.0 - CGFloat(k) * 0.45
                        carve.move(to: CGPoint(x: -hw * 0.55 * s, y: 0))
                        carve.addLine(to: CGPoint(x: 0, y: -hh * 0.50 * s))
                        carve.addLine(to: CGPoint(x: hw * 0.55 * s, y: 0))
                        carve.addLine(to: CGPoint(x: 0, y: hh * 0.50 * s))
                        carve.closeSubpath()
                    }
                }
                let carveStyle = StrokeStyle(lineWidth: 0.9, lineCap: .round, lineJoin: .round)
                sctx.stroke(carve.offsetBy(dx: 0.5, dy: 0.6), with: .color(Color.white.opacity(0.14)), style: carveStyle)
                sctx.stroke(carve, with: .color(cut.opacity(0.26)), style: carveStyle)
                // Sand drifted over one corner of the slab buries part of it.
                let bury: CGFloat = hw * 0.9
                let corner = CGPoint(x: buryLeft ? -hw : hw, y: buryTop ? -hh : hh)
                sctx.fill(Path(ellipseIn: CGRect(x: corner.x - bury, y: corner.y - bury * 0.7,
                                                 width: bury * 2, height: bury * 1.4)),
                          with: .radialGradient(Gradient(colors: [sand.opacity(0.80), sand.opacity(0.0)]),
                                                center: corner, startRadius: 0, endRadius: bury))
            }

            // 3. Wind-blown sand drifts: soft pale patches that cover the
            //    cracks beneath, each carrying a few ripple lines.
            let drifts: Int = max(4, Int(w * h / 30000))
            for _ in 0..<drifts {
                let dx: CGFloat = CGFloat(rng.nextUnit()) * w
                let dy: CGFloat = CGFloat(rng.nextUnit()) * h
                let rx: CGFloat = 60 + CGFloat(rng.nextUnit()) * 55
                let ry: CGFloat = 26 + CGFloat(rng.nextUnit()) * 18
                var dctx = ctx
                dctx.translateBy(x: dx, y: dy)
                dctx.scaleBy(x: 1, y: ry / rx)
                dctx.fill(Path(ellipseIn: CGRect(x: -rx, y: -rx, width: rx * 2, height: rx * 2)),
                          with: .radialGradient(Gradient(stops: [
                            .init(color: sand.opacity(0.62), location: 0.0),
                            .init(color: sand.opacity(0.40), location: 0.55),
                            .init(color: sand.opacity(0.0), location: 1.0)]),
                            center: .zero, startRadius: 0, endRadius: rx))
                // Ripples: short curved lines across the drift, a lit crest
                // over a soft shadow.
                let lines: Int = 3 + Int(rng.nextUnit() * 2.999)
                for k in 0..<lines {
                    let oy: CGFloat = (CGFloat(k) - CGFloat(lines - 1) / 2) * 7.5
                    let half: CGFloat = rx * CGFloat(0.55 + rng.nextUnit() * 0.25)
                    let sag: CGFloat = 3 + CGFloat(rng.nextUnit()) * 3
                    var rp = Path()
                    rp.move(to: CGPoint(x: dx - half, y: dy + oy))
                    rp.addQuadCurve(to: CGPoint(x: dx + half, y: dy + oy),
                                    control: CGPoint(x: dx, y: dy + oy - sag))
                    let rippleStyle = StrokeStyle(lineWidth: 1.0, lineCap: .round)
                    ctx.stroke(rp.offsetBy(dx: 0, dy: 1.4), with: .color(crackColor.opacity(0.10)), style: rippleStyle)
                    ctx.stroke(rp, with: .color(Color.white.opacity(0.15)), style: rippleStyle)
                }
            }

            // 4. A sparse scatter of pebbles, each with a small shadow.
            for _ in 0..<Int(w * h / 9000) {
                let px: CGFloat = CGFloat(rng.nextUnit()) * w
                let py: CGFloat = CGFloat(rng.nextUnit()) * h
                let pr: CGFloat = 0.9 + CGFloat(rng.nextUnit()) * 1.2
                ctx.fill(Path(ellipseIn: CGRect(x: px - pr + 0.6, y: py - pr * 0.7 + 0.8, width: pr * 2, height: pr * 1.4)),
                         with: .color(cut.opacity(0.16)))
                ctx.fill(Path(ellipseIn: CGRect(x: px - pr, y: py - pr * 0.7, width: pr * 2, height: pr * 1.4)),
                         with: .color(Color(red: 0.64, green: 0.50, blue: 0.32).opacity(0.50)))
            }
        }
    }

    /// Stormcloud — darker and lighter soft cloud shapes over slate.
    private var stormcloudFloor: some View {
        Canvas { ctx, size in
            var rng = SeededRNG(seed: 0x5707_C1)
            let clouds: Int = max(8, Int(size.width * size.height / 7000))
            for _ in 0..<clouds {
                let cx: CGFloat = CGFloat(rng.nextUnit()) * size.width
                let cy: CGFloat = CGFloat(rng.nextUnit()) * size.height
                let dark: Bool = rng.nextUnit() < 0.55
                let tint: Color = dark ? Color.black.opacity(0.10) : Color.white.opacity(0.07)
                for _ in 0..<5 {
                    let r: CGFloat = 14 + CGFloat(rng.nextUnit()) * 22
                    let ox: CGFloat = CGFloat(rng.nextUnit() - 0.5) * 50
                    let oy: CGFloat = CGFloat(rng.nextUnit() - 0.5) * 18
                    let center = CGPoint(x: cx + ox, y: cy + oy)
                    ctx.fill(Path(ellipseIn: CGRect(x: center.x - r, y: center.y - r * 0.7,
                                                    width: r * 2, height: r * 1.4)),
                             with: .radialGradient(Gradient(colors: [tint, .clear]),
                                                   center: center, startRadius: 0, endRadius: r))
                }
            }
        }
    }

    /// Sugar (Candyland) — an iced-cake floor.  Standard audit: the old floor
    /// was one sugar crystal every few points across the whole screen, a
    /// pattern rather than a place.  Now it is pale pink icing with soft
    /// white drifts of icing sugar, a few faint swirls from the palette
    /// knife, and candy sprinkles scattered sparsely (short rounded sticks
    /// in five soft colors, each with a tiny shadow), with a sugar pearl
    /// here and there.  Kept pale so pits, coins and the goal stand out.
    /// Still: one Canvas, seeded, no clock.
    private var sugarFloor: some View {
        Canvas { ctx, size in
            let w: CGFloat = size.width, h: CGFloat = size.height
            var rng = SeededRNG(seed: 0x5_06A2)
            // Drifts of icing sugar.
            let drifts: Int = max(3, min(10, Int(w * h / 52000)))
            for _ in 0..<drifts {
                let x: CGFloat = CGFloat(rng.nextUnit()) * w
                let y: CGFloat = CGFloat(rng.nextUnit()) * h
                let r: CGFloat = 46 + CGFloat(rng.nextUnit()) * 60
                ctx.fill(Path(ellipseIn: CGRect(x: x - r, y: y - r * 0.7, width: r * 2, height: r * 1.4)),
                         with: .radialGradient(Gradient(colors: [Color.white.opacity(0.42), .clear]),
                                               center: CGPoint(x: x, y: y), startRadius: 0, endRadius: r))
            }
            // Palette-knife swirls: a few wide, faint arcs.
            let swirls: Int = max(2, min(7, Int(w * h / 80000)))
            for _ in 0..<swirls {
                let x: CGFloat = CGFloat(rng.nextUnit()) * w
                let y: CGFloat = CGFloat(rng.nextUnit()) * h
                let r: CGFloat = 60 + CGFloat(rng.nextUnit()) * 70
                let a0: Double = rng.nextUnit() * 360
                var arc = Path()
                arc.addArc(center: CGPoint(x: x, y: y), radius: r, startAngle: .degrees(a0),
                           endAngle: .degrees(a0 + 70 + rng.nextUnit() * 50), clockwise: false)
                ctx.stroke(arc.offsetBy(dx: 0, dy: 1.6), with: .color(Color(red: 0.80, green: 0.50, blue: 0.62).opacity(0.10)),
                           style: StrokeStyle(lineWidth: 5, lineCap: .round))
                ctx.stroke(arc, with: .color(Color.white.opacity(0.30)),
                           style: StrokeStyle(lineWidth: 5, lineCap: .round))
            }
            // Sprinkles, sparse.
            let colors: [Color] = [Color(red: 0.96, green: 0.44, blue: 0.62), Color(red: 0.42, green: 0.74, blue: 0.94),
                                   Color(red: 0.98, green: 0.80, blue: 0.36), Color(red: 0.54, green: 0.84, blue: 0.62),
                                   Color(red: 0.72, green: 0.56, blue: 0.92)]
            let sprinkles: Int = max(10, min(120, Int(w * h / 3600)))
            for i in 0..<sprinkles {
                let x: CGFloat = CGFloat(rng.nextUnit()) * w
                let y: CGFloat = CGFloat(rng.nextUnit()) * h
                let a: Double = rng.nextUnit() * .pi
                let len: CGFloat = 3.2 + CGFloat(rng.nextUnit()) * 1.6
                let dx: CGFloat = CGFloat(cos(a)) * len, dy: CGFloat = CGFloat(sin(a)) * len
                if i % 9 == 8 {
                    // A sugar pearl.
                    let r: CGFloat = 1.9
                    ctx.fill(Path(ellipseIn: CGRect(x: x - r + 0.6, y: y - r + 0.9, width: r * 2, height: r * 2)),
                             with: .color(Color(red: 0.62, green: 0.36, blue: 0.48).opacity(0.16)))
                    ctx.fill(Path(ellipseIn: CGRect(x: x - r, y: y - r, width: r * 2, height: r * 2)),
                             with: .color(Color.white.opacity(0.85)))
                    continue
                }
                var stick = Path()
                stick.move(to: CGPoint(x: x - dx, y: y - dy))
                stick.addLine(to: CGPoint(x: x + dx, y: y + dy))
                ctx.stroke(stick.offsetBy(dx: 0.6, dy: 0.9), with: .color(Color(red: 0.62, green: 0.36, blue: 0.48).opacity(0.16)),
                           style: StrokeStyle(lineWidth: 2.0, lineCap: .round))
                ctx.stroke(stick, with: .color(colors[i % colors.count].opacity(0.62)),
                           style: StrokeStyle(lineWidth: 2.0, lineCap: .round))
                ctx.stroke(stick.offsetBy(dx: -0.3, dy: -0.4), with: .color(Color.white.opacity(0.30)),
                           style: StrokeStyle(lineWidth: 0.6, lineCap: .round))
            }
        }
    }

    /// Petal Path (Bloom) — a pale garden path after the roses have dropped
    /// their petals.  Big worn flagstones with soft, uneven joints; moss in a
    /// few of the joints; and, scattered sparsely, fallen rose petals in
    /// three pinks (each with a small shadow and a crease), with the odd
    /// green leaf.  Still: one Canvas, seeded, no clock.
    private var petalPathFloor: some View {
        Canvas { ctx, size in
            let w: CGFloat = size.width, h: CGFloat = size.height
            // Flagstone joints on a loose grid, each crossing nudged off line.
            let cell: CGFloat = 92
            let cols: Int = Int(ceil(w / cell)) + 1
            let rows: Int = Int(ceil(h / cell)) + 1
            func node(_ i: Int, _ j: Int) -> CGPoint {
                let a: Double = abs(sin(Double(i) * 12.9898 + Double(j) * 78.233) * 43758.5453)
                    .truncatingRemainder(dividingBy: 1.0)
                let b: Double = abs(sin(Double(i) * 39.3467 + Double(j) * 11.135) * 24634.6345)
                    .truncatingRemainder(dividingBy: 1.0)
                return CGPoint(x: CGFloat(i) * cell + CGFloat(a - 0.5) * cell * 0.46,
                               y: CGFloat(j) * cell + CGFloat(b - 0.5) * cell * 0.46)
            }
            let joint = Color(red: 0.56, green: 0.48, blue: 0.42)
            let moss = Color(red: 0.42, green: 0.58, blue: 0.34)
            for j in 0...rows {
                for i in 0...cols {
                    let p0 = node(i, j)
                    let right = node(i + 1, j)
                    let down = node(i, j + 1)
                    // Brick-like stagger: skip every other vertical joint.
                    var seam = Path()
                    seam.move(to: p0); seam.addLine(to: right)
                    if (i + j) % 2 == 0 { seam.move(to: p0); seam.addLine(to: down) }
                    ctx.stroke(seam.offsetBy(dx: 0, dy: 1.2), with: .color(Color.white.opacity(0.30)),
                               style: StrokeStyle(lineWidth: 1.6, lineCap: .round))
                    ctx.stroke(seam, with: .color(joint.opacity(0.26)),
                               style: StrokeStyle(lineWidth: 1.6, lineCap: .round))
                    // Moss in some joints.
                    if (i * 7 + j * 13) % 5 == 0 {
                        for q in 0..<4 {
                            let u: CGFloat = 0.25 + 0.14 * CGFloat(q)
                            let mx: CGFloat = p0.x + (right.x - p0.x) * u
                            let my: CGFloat = p0.y + (right.y - p0.y) * u
                            let mr: CGFloat = 1.6 + CGFloat(q % 2) * 0.9
                            ctx.fill(Path(ellipseIn: CGRect(x: mx - mr, y: my - mr, width: mr * 2, height: mr * 2)),
                                     with: .color(moss.opacity(0.34)))
                        }
                    }
                }
            }
            // Fallen petals and the odd leaf, sparse.
            var rng = SeededRNG(seed: 0xB1_00_7E7A)
            let pinks: [Color] = [Color(red: 0.94, green: 0.50, blue: 0.64), Color(red: 0.98, green: 0.70, blue: 0.78),
                                  Color(red: 0.82, green: 0.28, blue: 0.46)]
            let count: Int = max(8, min(60, Int(w * h / 8200)))
            for i in 0..<count {
                let x: CGFloat = CGFloat(rng.nextUnit()) * w
                let y: CGFloat = CGFloat(rng.nextUnit()) * h
                let rot: Double = rng.nextUnit() * 2.0 * .pi
                let sz: CGFloat = 4.2 + CGFloat(rng.nextUnit()) * 2.6
                let ca: CGFloat = CGFloat(cos(rot)), sa: CGFloat = CGFloat(sin(rot))
                func rp(_ px: CGFloat, _ py: CGFloat) -> CGPoint {
                    CGPoint(x: x + px * ca - py * sa, y: y + px * sa + py * ca)
                }
                let isLeaf: Bool = i % 7 == 6
                var shape = Path()
                if isLeaf {
                    shape.move(to: rp(-sz, 0))
                    shape.addQuadCurve(to: rp(sz, 0), control: rp(0, -sz * 0.62))
                    shape.addQuadCurve(to: rp(-sz, 0), control: rp(0, sz * 0.62))
                } else {
                    // A petal: pointed at the base, broad and softly notched at the tip.
                    shape.move(to: rp(-sz, 0))
                    shape.addCurve(to: rp(sz * 0.78, -sz * 0.34), control1: rp(-sz * 0.4, -sz * 0.95),
                                   control2: rp(sz * 0.5, -sz * 0.86))
                    shape.addQuadCurve(to: rp(sz * 0.60, 0), control: rp(sz * 0.72, -sz * 0.12))
                    shape.addQuadCurve(to: rp(sz * 0.78, sz * 0.34), control: rp(sz * 0.72, sz * 0.12))
                    shape.addCurve(to: rp(-sz, 0), control1: rp(sz * 0.5, sz * 0.86),
                                   control2: rp(-sz * 0.4, sz * 0.95))
                }
                shape.closeSubpath()
                ctx.fill(shape.offsetBy(dx: 0.9, dy: 1.4), with: .color(Color(red: 0.36, green: 0.26, blue: 0.24).opacity(0.16)))
                ctx.fill(shape, with: .color(isLeaf ? Color(red: 0.36, green: 0.56, blue: 0.30).opacity(0.62)
                                                    : pinks[i % pinks.count].opacity(0.66)))
                var crease = Path()
                crease.move(to: rp(-sz * 0.8, 0)); crease.addLine(to: rp(sz * 0.45, 0))
                ctx.stroke(crease, with: .color(isLeaf ? Color(red: 0.18, green: 0.34, blue: 0.16).opacity(0.45)
                                                       : Color(red: 0.62, green: 0.14, blue: 0.30).opacity(0.34)),
                           lineWidth: 0.5)
            }
        }
    }

    /// Court — hardwood planks with grain, and a white court-line arc.
    private var courtFloor: some View {
        Canvas { ctx, size in
            var rng = SeededRNG(seed: 0xC0_0127)
            let seamColor = Color(red: 0.45, green: 0.28, blue: 0.12).opacity(0.28)
            let jointColor = Color(red: 0.45, green: 0.28, blue: 0.12).opacity(0.22)
            let grainColor = Color(red: 0.55, green: 0.34, blue: 0.14).opacity(0.14)
            let plank: CGFloat = 16
            var x: CGFloat = 0
            var col = 0
            while x < size.width {
                // A tone per plank.
                let warm: Bool = rng.nextUnit() < 0.5
                let toneAlpha: Double = 0.04 + rng.nextUnit() * 0.04
                let tone: Color = warm ? Color(red: 0.5, green: 0.3, blue: 0.1).opacity(toneAlpha)
                                       : Color.white.opacity(toneAlpha)
                ctx.fill(Path(CGRect(x: x, y: 0, width: plank, height: size.height)), with: .color(tone))
                // Plank seam.
                var seam = Path()
                seam.move(to: CGPoint(x: x, y: 0))
                seam.addLine(to: CGPoint(x: x, y: size.height))
                ctx.stroke(seam, with: .color(seamColor), lineWidth: 0.7)
                // Staggered butt joints.
                var y: CGFloat = col % 2 == 0 ? 0 : 60
                while y < size.height {
                    var joint = Path()
                    joint.move(to: CGPoint(x: x, y: y))
                    joint.addLine(to: CGPoint(x: x + plank, y: y))
                    ctx.stroke(joint, with: .color(jointColor), lineWidth: 0.6)
                    y += 120
                }
                // Two grain lines.
                for g in 0..<2 {
                    let jitter: CGFloat = CGFloat(rng.nextUnit() - 0.5) * 3
                    let gx: CGFloat = x + plank * (0.3 + 0.4 * CGFloat(g)) + jitter
                    var grain = Path()
                    grain.move(to: CGPoint(x: gx, y: 0))
                    var gy: CGFloat = 12
                    while gy <= size.height + 12 {
                        let wobble: CGFloat = CGFloat(sin(Double(gy) * 0.03 + Double(col))) * 1.2
                        grain.addLine(to: CGPoint(x: gx + wobble, y: gy))
                        gy += 12
                    }
                    ctx.stroke(grain, with: .color(grainColor), lineWidth: 0.5)
                }
                x += plank
                col += 1
            }
            // Court-line arc near the bottom.
            var arc = Path()
            arc.addArc(center: CGPoint(x: size.width / 2, y: size.height),
                       radius: min(size.width, size.height) * 0.42,
                       startAngle: .degrees(180), endAngle: .degrees(360), clockwise: false)
            ctx.stroke(arc, with: .color(Color.white.opacity(0.55)), lineWidth: 2)
        }
    }

}

/// The animated texture a Legendary boundary wears over its base stroke;
/// nothing for the others.  `cornerRadius` is the ring's corner: the screen
/// curve in the game, the card corner in a preview.  Callers leave it out
/// entirely under Reduce Motion (the plain base stroke remains).
struct BoundaryOverlayView: View {
    let boundary: Boundary
    let cornerRadius: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.cosmeticMotion) private var cosmeticMotion
    /// A frozen Shop tile's hero instant (see CosmeticTileMotion).
    @Environment(\.cosmeticHeroTime) private var heroTime

    @ViewBuilder
    var body: some View {
        switch boundary {
        case .obsidian:     obsidianBorderOverlay
        case .candy:        candyBorderOverlay
        case .circuit:      circuitBorderOverlay
        case .molten:       moltenBorderOverlay
        case .starlight:    starlightBorderOverlay
        case .aurora:       auroraBorderOverlay
        case .corona:       coronaBorderOverlay
        case .storm:        stormBorderOverlay
        case .confetti:     confettiBorderOverlay
        case .starSpangled: starSpangledBorderOverlay
        case .rainbow:      rainbowBorderOverlay
        case .marquee:      marqueeBorderOverlay
        case .stainedGlass: stainedGlassBorderOverlay
        // Themed Standard / Rare walls (see "Themed Standard / Rare boundaries").
        case .ember:        emberBorderOverlay
        case .notebook:     notebookBorderOverlay
        case .fairway:      fairwayBorderOverlay
        case .sunset:       sunsetBorderOverlay
        case .pastel:       pastelBorderOverlay
        case .citrus:       citrusBorderOverlay
        case .holly:        hollyBorderOverlay
        case .autumn:       autumnBorderOverlay
        case .lantern:      lanternBorderOverlay
        case .hardwood:     hardwoodBorderOverlay
        case .flare:        flareBorderOverlay
        case .breakers:     breakersBorderOverlay
        case .thunderbolt:  thunderboltBorderOverlay
        case .velvet:       velvetBorderOverlay
        case .marble:       marbleBorderOverlay
        case .mahogany:     mahoganyBorderOverlay
        case .sandstone:    sandstoneBorderOverlay
        case .abyss:        abyssBorderOverlay
        case .brass:        brassBorderOverlay
        case .neon:         neonBorderOverlay
        case .gold:         goldBorderOverlay
        case .ice:          iceBorderOverlay
        case .cloud:        cloudBorderOverlay
        case .tide:         tideBorderOverlay
        case .phantom:      phantomBorderOverlay
        case .amethyst:     amethystBorderOverlay
        case .chrome:       chromeBorderOverlay
        case .hull:         hullBorderOverlay        // Quality round: Space Traveler
        case .rose:         roseBorderOverlay        // Standard audit: Bloom
        case .waitingRoom:  WaitingRoomBoundaryOverlay(cornerRadius: cornerRadius)   // End room gift (1.1)
        default:            EmptyView()
        }
    }

    /// The border ring shape, inset so a centred `.stroke(lineWidth: 4)`
    /// occupies the same pixels as the base `strokeBorder(lineWidth: 4)`.
    private func borderRing() -> some InsettableShape {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .inset(by: 2)
    }

    /// A glowing segment of the border ring at perimeter position
    /// `position` (0…1, wraps) spanning `length` of the perimeter.
    /// Drawn as two trims so segments crossing the trim origin still render.
    private func borderTrimSegment(at position: Double,
                                   length: Double,
                                   color: Color,
                                   lineWidth: CGFloat,
                                   blur: CGFloat) -> some View {
        let raw: Double = position.truncatingRemainder(dividingBy: 1.0)
        let start: Double = raw < 0 ? raw + 1.0 : raw
        let end: Double = start + length
        let firstEnd: Double = min(1.0, end)
        let wrapEnd: Double = max(0.0, end - 1.0)
        return ZStack {
            borderRing()
                .trim(from: CGFloat(start), to: CGFloat(firstEnd))
                .stroke(color, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
            borderRing()
                .trim(from: 0, to: CGFloat(wrapEnd))
                .stroke(color, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
        }
        .blur(radius: blur)
    }

    /// Obsidian — molten glass: the dark base stroke carries a slow-drifting
    /// purple-tinted sheen (plus a fainter trailing echo) and an occasional
    /// ember-glow pulse that creeps along the rim.
    private var obsidianBorderOverlay: some View {
        TimelineView(.animation(minimumInterval: cosmeticMotion.frameInterval(1.0 / 30.0), paused: cosmeticMotion.isPaused(reduceMotion: reduceMotion))) { tl in
            let t: Double = (heroTime ?? tl.date.timeIntervalSinceReferenceDate)
            let sheenPos: Double = (t * 0.040).truncatingRemainder(dividingBy: 1.0)
            let echoPos: Double = sheenPos + 0.47
            let emberPos: Double = (t * 0.012 + 0.31).truncatingRemainder(dividingBy: 1.0)
            let emberGate: Double = max(0.0, sin(t * 0.55))
            let emberGlow: Double = pow(emberGate, 5.0)          // brief, occasional
            let sheen: Color = Color(red: 0.58, green: 0.42, blue: 0.92)
            let echo: Color = Color(red: 0.44, green: 0.33, blue: 0.78)
            let ember: Color = Color(red: 1.00, green: 0.46, blue: 0.16)
            ZStack {
                borderTrimSegment(at: sheenPos, length: 0.16,
                                  color: sheen.opacity(0.55), lineWidth: 4, blur: 1.5)
                borderTrimSegment(at: echoPos, length: 0.10,
                                  color: echo.opacity(0.38), lineWidth: 4, blur: 2.2)
                borderTrimSegment(at: emberPos, length: 0.05,
                                  color: ember.opacity(0.80 * emberGlow), lineWidth: 5, blur: 3.0)
            }
        }
    }

    /// Candy (Candyland) — a candy cane laid round the screen: white and
    /// deep-red stripes over the pink wall, with a soft glint of sugar.
    /// Standard audit: the stripes used to scroll at 16 points a second and
    /// the glint pulsed twice a second; now the stripes creep at 5 points a
    /// second and the glint takes about 35 seconds a lap without pulsing.
    /// Frozen (still striped) under Reduce Motion.
    private var candyBorderOverlay: some View {
        motionClock { t in
            let scroll: CGFloat = CGFloat((t * 5.0).truncatingRemainder(dividingBy: 28.0))
            let glintPos: Double = (t * 0.028 + 0.12).truncatingRemainder(dividingBy: 1.0)
            let stripeRed: Color = Color(red: 0.85, green: 0.16, blue: 0.34)
            ZStack {
                borderRing()
                    .stroke(Color.white.opacity(0.90),
                            style: StrokeStyle(lineWidth: 4, dash: [8, 20], dashPhase: scroll))
                borderRing()
                    .stroke(stripeRed.opacity(0.85),
                            style: StrokeStyle(lineWidth: 4, dash: [8, 20], dashPhase: scroll - 14.0))
                // A lit edge along the inside, so the cane looks round.
                ring(3.3).stroke(Color.white.opacity(0.35), lineWidth: 0.8)
                borderTrimSegment(at: glintPos, length: 0.05,
                                  color: Color.white.opacity(0.40),
                                  lineWidth: 5, blur: 2.0)
            }
        }
    }

    /// Circuit — dark teal board with brighter trace-segments travelling
    /// around the ring like signals, plus three fixed nodes that blink
    /// intermittently.
    private var circuitBorderOverlay: some View {
        TimelineView(.animation(minimumInterval: cosmeticMotion.frameInterval(1.0 / 30.0), paused: cosmeticMotion.isPaused(reduceMotion: reduceMotion))) { tl in
            let t: Double = (heroTime ?? tl.date.timeIntervalSinceReferenceDate)
            let tracePhase: CGFloat = CGFloat((-t * 26.0).truncatingRemainder(dividingBy: 46.0))
            let signalPos: Double = (t * 0.09).truncatingRemainder(dividingBy: 1.0)
            let blinkA: Double = pow(max(0.0, sin(t * 2.3)), 6.0)
            let blinkB: Double = pow(max(0.0, sin(t * 1.7 + 2.1)), 6.0)
            let blinkC: Double = pow(max(0.0, sin(t * 2.9 + 4.4)), 6.0)
            let board: Color = Color(red: 0.05, green: 0.20, blue: 0.18)
            let trace: Color = Color(red: 0.35, green: 1.00, blue: 0.78)
            let node: Color = Color(red: 0.80, green: 1.00, blue: 0.92)
            ZStack {
                // Dark teal board laid over the base stroke.
                borderRing()
                    .stroke(board.opacity(0.85), lineWidth: 4)
                // Etched traces drifting like clocked signals.
                borderRing()
                    .stroke(trace.opacity(0.85),
                            style: StrokeStyle(lineWidth: 2, dash: [16, 30], dashPhase: tracePhase))
                // One bright packet racing the ring.
                borderTrimSegment(at: signalPos, length: 0.03,
                                  color: trace.opacity(0.95), lineWidth: 3, blur: 1.5)
                // Fixed solder nodes, blinking out of phase.
                borderTrimSegment(at: 0.12, length: 0.012,
                                  color: node.opacity(0.90 * blinkA), lineWidth: 5, blur: 1.0)
                borderTrimSegment(at: 0.55, length: 0.012,
                                  color: node.opacity(0.90 * blinkB), lineWidth: 5, blur: 1.0)
                borderTrimSegment(at: 0.82, length: 0.012,
                                  color: node.opacity(0.90 * blinkC), lineWidth: 5, blur: 1.0)
            }
        }
    }

    // MARK: Collection boundaries (animated)
    //
    // Same toolkit as the originals: dashes scrolled by `dashPhase` and glowing
    // trims travelling the ring, all driven by one 30 fps TimelineView each.

    /// Molten — dark crust with two slow glowing lava seams creeping around
    /// the rim and a brighter orange crack that flares now and then.
    private var moltenBorderOverlay: some View {
        TimelineView(.animation(minimumInterval: cosmeticMotion.frameInterval(1.0 / 30.0), paused: cosmeticMotion.isPaused(reduceMotion: reduceMotion))) { tl in
            let t: Double = (heroTime ?? tl.date.timeIntervalSinceReferenceDate)
            let seamA: Double = (t * 0.030).truncatingRemainder(dividingBy: 1.0)
            let seamB: Double = seamA + 0.52
            let flarePos: Double = (t * 0.018 + 0.2).truncatingRemainder(dividingBy: 1.0)
            let flare: Double = pow(max(0.0, sin(t * 0.8)), 4.0)
            let lava: Color = Color(red: 1.00, green: 0.38, blue: 0.08)
            let hot: Color = Color(red: 1.00, green: 0.78, blue: 0.30)
            ZStack {
                borderRing()
                    .stroke(lava.opacity(0.35),
                            style: StrokeStyle(lineWidth: 2, dash: [3, 11],
                                               dashPhase: CGFloat((t * 4.0).truncatingRemainder(dividingBy: 14.0))))
                borderTrimSegment(at: seamA, length: 0.18,
                                  color: lava.opacity(0.70), lineWidth: 4, blur: 2.0)
                borderTrimSegment(at: seamB, length: 0.12,
                                  color: lava.opacity(0.55), lineWidth: 4, blur: 2.5)
                borderTrimSegment(at: flarePos, length: 0.04,
                                  color: hot.opacity(0.90 * flare), lineWidth: 5, blur: 3.0)
            }
        }
    }

    /// Starlight — a night-blue rim scattered with tiny stars that twinkle
    /// out of phase, plus a slow shooting star.
    private var starlightBorderOverlay: some View {
        TimelineView(.animation(minimumInterval: cosmeticMotion.frameInterval(1.0 / 30.0), paused: cosmeticMotion.isPaused(reduceMotion: reduceMotion))) { tl in
            let t: Double = (heroTime ?? tl.date.timeIntervalSinceReferenceDate)
            let star: Color = Color(red: 0.92, green: 0.94, blue: 1.00)
            let shootPos: Double = (t * 0.07).truncatingRemainder(dividingBy: 1.0)
            let shootGate: Double = pow(max(0.0, sin(t * 0.45)), 3.0)
            ZStack {
                ForEach(0..<14, id: \.self) { i in
                    let k: Double = Double(i)
                    let pos: Double = k / 14.0 + 0.031 * Double(i % 3)
                    let wave: Double = sin(t * (1.1 + 0.17 * k) + k * 1.7)
                    let twinkle: Double = 0.25 + 0.75 * pow(max(0.0, wave), 3.0)
                    borderTrimSegment(at: pos, length: 0.006,
                                      color: star.opacity(twinkle), lineWidth: 3, blur: 0.6)
                }
                borderTrimSegment(at: shootPos, length: 0.05,
                                  color: star.opacity(0.85 * shootGate), lineWidth: 2, blur: 1.2)
            }
        }
    }

    /// Aurora — soft green and violet curtains drifting in opposite
    /// directions around the rim.
    private var auroraBorderOverlay: some View {
        TimelineView(.animation(minimumInterval: cosmeticMotion.frameInterval(1.0 / 30.0), paused: cosmeticMotion.isPaused(reduceMotion: reduceMotion))) { tl in
            let t: Double = (heroTime ?? tl.date.timeIntervalSinceReferenceDate)
            let green: Color = Color(red: 0.30, green: 1.00, blue: 0.62)
            let violet: Color = Color(red: 0.66, green: 0.42, blue: 1.00)
            let teal: Color = Color(red: 0.30, green: 0.86, blue: 0.96)
            let a: Double = (t * 0.035).truncatingRemainder(dividingBy: 1.0)
            let b: Double = 1.0 - (t * 0.027).truncatingRemainder(dividingBy: 1.0)
            let breathe: Double = 0.55 + 0.45 * sin(t * 0.9)
            ZStack {
                borderTrimSegment(at: a, length: 0.28,
                                  color: green.opacity(0.55 * breathe), lineWidth: 5, blur: 3.5)
                borderTrimSegment(at: a + 0.5, length: 0.20,
                                  color: teal.opacity(0.45), lineWidth: 4, blur: 3.0)
                borderTrimSegment(at: b, length: 0.24,
                                  color: violet.opacity(0.50 * (1.4 - breathe)), lineWidth: 5, blur: 3.5)
            }
        }
    }

    /// Corona — the eclipse: a black rim with a thin gold halo and one
    /// bright flare travelling slowly around it.
    private var coronaBorderOverlay: some View {
        TimelineView(.animation(minimumInterval: cosmeticMotion.frameInterval(1.0 / 30.0), paused: cosmeticMotion.isPaused(reduceMotion: reduceMotion))) { tl in
            let t: Double = (heroTime ?? tl.date.timeIntervalSinceReferenceDate)
            let gold: Color = Color(red: 1.00, green: 0.82, blue: 0.42)
            let flarePos: Double = (t * 0.045).truncatingRemainder(dividingBy: 1.0)
            let halo: Double = 0.40 + 0.20 * sin(t * 1.3)
            ZStack {
                borderRing()
                    .stroke(gold.opacity(halo), lineWidth: 1)
                    .blur(radius: 1.0)
                borderTrimSegment(at: flarePos, length: 0.08,
                                  color: gold.opacity(0.90), lineWidth: 4, blur: 2.5)
                borderTrimSegment(at: flarePos + 0.5, length: 0.03,
                                  color: gold.opacity(0.45), lineWidth: 3, blur: 2.0)
            }
        }
    }

    /// Storm — a slate rim with drifting rain streaks and an occasional
    /// lightning flash that lights a long stretch of the border.
    private var stormBorderOverlay: some View {
        TimelineView(.animation(minimumInterval: cosmeticMotion.frameInterval(1.0 / 30.0), paused: cosmeticMotion.isPaused(reduceMotion: reduceMotion))) { tl in
            let t: Double = (heroTime ?? tl.date.timeIntervalSinceReferenceDate)
            let rain: Color = Color(red: 0.70, green: 0.80, blue: 0.95)
            let bolt: Color = Color(red: 0.86, green: 0.90, blue: 1.00)
            let flash: Double = pow(max(0.0, sin(t * 1.9)), 24.0)   // short, sharp
            let boltPos: Double = (floor(t * 0.30) * 0.37).truncatingRemainder(dividingBy: 1.0)
            ZStack {
                borderRing()
                    .stroke(rain.opacity(0.40),
                            style: StrokeStyle(lineWidth: 2, dash: [6, 12],
                                               dashPhase: CGFloat((t * 30.0).truncatingRemainder(dividingBy: 18.0))))
                borderTrimSegment(at: boltPos, length: 0.22,
                                  color: bolt.opacity(0.95 * flash), lineWidth: 5, blur: 2.5)
            }
        }
    }

    /// Confetti — bright dashes in four colors scrolling around the rim.
    private var confettiBorderOverlay: some View {
        TimelineView(.animation(minimumInterval: cosmeticMotion.frameInterval(1.0 / 30.0), paused: cosmeticMotion.isPaused(reduceMotion: reduceMotion))) { tl in
            let t: Double = (heroTime ?? tl.date.timeIntervalSinceReferenceDate)
            let scroll: CGFloat = CGFloat((t * 18.0).truncatingRemainder(dividingBy: 40.0))
            let colors: [Color] = [Color(red: 1.00, green: 0.82, blue: 0.24),
                                   Color(red: 1.00, green: 0.36, blue: 0.56),
                                   Color(red: 0.36, green: 0.82, blue: 1.00),
                                   Color(red: 0.56, green: 1.00, blue: 0.48)]
            ZStack {
                ForEach(0..<4, id: \.self) { i in
                    borderRing()
                        .stroke(colors[i].opacity(0.90),
                                style: StrokeStyle(lineWidth: 4, lineCap: .round, dash: [4, 36],
                                                   dashPhase: scroll - CGFloat(i) * 10.0))
                }
            }
        }
    }

    /// Star-Spangled — red and white bunting stripes scrolling over the
    /// navy base, with a twinkling white star now and then.
    private var starSpangledBorderOverlay: some View {
        TimelineView(.animation(minimumInterval: cosmeticMotion.frameInterval(1.0 / 30.0), paused: cosmeticMotion.isPaused(reduceMotion: reduceMotion))) { tl in
            let t: Double = (heroTime ?? tl.date.timeIntervalSinceReferenceDate)
            let scroll: CGFloat = CGFloat((t * 12.0).truncatingRemainder(dividingBy: 36.0))
            let red: Color = Color(red: 0.86, green: 0.16, blue: 0.22)
            let starPos: Double = (t * 0.05).truncatingRemainder(dividingBy: 1.0)
            ZStack {
                borderRing()
                    .stroke(red.opacity(0.85),
                            style: StrokeStyle(lineWidth: 4, dash: [9, 27], dashPhase: scroll))
                borderRing()
                    .stroke(Color.white.opacity(0.85),
                            style: StrokeStyle(lineWidth: 4, dash: [9, 27], dashPhase: scroll - 18.0))
                borderTrimSegment(at: starPos, length: 0.01,
                                  color: Color.white.opacity(0.6 + 0.4 * sin(t * 4.0)),
                                  lineWidth: 6, blur: 1.5)
            }
        }
    }

    /// Rainbow — the full spectrum laid around the rim, slowly rotating.
    private var rainbowBorderOverlay: some View {
        TimelineView(.animation(minimumInterval: cosmeticMotion.frameInterval(1.0 / 30.0), paused: cosmeticMotion.isPaused(reduceMotion: reduceMotion))) { tl in
            let t: Double = (heroTime ?? tl.date.timeIntervalSinceReferenceDate)
            let spin: Double = (t * 30.0).truncatingRemainder(dividingBy: 360.0)
            borderRing()
                .stroke(AngularGradient(
                            gradient: Gradient(colors: [.red, .orange, .yellow, .green,
                                                        .cyan, .blue, .purple, .red]),
                            center: .center,
                            angle: .degrees(spin)),
                        lineWidth: 4)
                .opacity(0.90)
        }
    }

    /// Marquee (Nightclub) — a row of warm bulbs round the screen, like the
    /// sign over a club door.  Standard audit: the bulbs used to jump six
    /// times a second.  Now every bulb stays in place and the row glows in
    /// three groups, each rising and falling smoothly one after the other on
    /// a 6-second cycle (no bulb ever goes dark).  Frozen, bulbs lit, under
    /// Reduce Motion.
    private var marqueeBorderOverlay: some View {
        motionClock { t in
            let bulb: Color = Color(red: 1.00, green: 0.86, blue: 0.46)
            ZStack {
                ForEach(0..<3, id: \.self) { i in
                    let wavePhase: Double = t * 2.0 * Double.pi / 6.0 - Double(i) * 2.0 * Double.pi / 3.0
                    let wave: Double = 0.5 + 0.5 * sin(wavePhase)
                    let level: Double = 0.50 + 0.50 * wave
                    borderRing()
                        .stroke(bulb.opacity(level),
                                style: StrokeStyle(lineWidth: 4, lineCap: .round, dash: [0.1, 23.9],
                                                   dashPhase: -CGFloat(i) * 8.0))
                        .shadow(color: bulb.opacity(0.55 * wave), radius: 2)
                }
                // The hot filament in the middle of every bulb.
                borderRing()
                    .stroke(Color.white.opacity(0.70),
                            style: StrokeStyle(lineWidth: 1.4, lineCap: .round, dash: [0.1, 7.9]))
            }
        }
    }

    /// Stained Glass — panes of jewel color along the rim that brighten and
    /// dim one after another, as if light were passing behind them.
    private var stainedGlassBorderOverlay: some View {
        TimelineView(.animation(minimumInterval: cosmeticMotion.frameInterval(1.0 / 30.0), paused: cosmeticMotion.isPaused(reduceMotion: reduceMotion))) { tl in
            let t: Double = (heroTime ?? tl.date.timeIntervalSinceReferenceDate)
            let panes: [Color] = [Color(red: 0.86, green: 0.18, blue: 0.24),
                                  Color(red: 0.20, green: 0.40, blue: 0.92),
                                  Color(red: 0.98, green: 0.76, blue: 0.20),
                                  Color(red: 0.20, green: 0.68, blue: 0.40),
                                  Color(red: 0.56, green: 0.26, blue: 0.80)]
            ZStack {
                ForEach(0..<20, id: \.self) { i in
                    let k: Double = Double(i)
                    let glow: Double = 0.35 + 0.55 * max(0.0, sin(t * 0.8 - k * 0.45))
                    borderTrimSegment(at: Double(i) / 20.0 + 0.004, length: 0.042,
                                      color: panes[i % panes.count].opacity(glow),
                                      lineWidth: 4, blur: 0.4)
                }
            }
        }
    }

    // MARK: Themed Standard / Rare boundaries
    //
    // Textures confined to the ring's band (a few points at the screen edge).
    // Standard ones and the still Rare ones have no clock at all; the moving
    // Rare ones run on one 30 fps TimelineView each, move slowly, and freeze
    // under Reduce Motion (t = 0) or on a Shop tile's hero instant.

    /// The ring inset a further `d` points from the base ring, for thin
    /// lines laid inside the band.
    private func ring(_ d: CGFloat) -> some InsettableShape {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .inset(by: d)
    }

    /// Clock for the moving Rare walls.
    private func motionClock<V: View>(@ViewBuilder _ content: @escaping (Double) -> V) -> some View {
        // Paused outright under Reduce Motion (even in play, where the
        // motion mode is `.live`), so a frozen wall costs no frames.
        TimelineView(.animation(minimumInterval: cosmeticMotion.frameInterval(1.0 / 30.0),
                                paused: reduceMotion || cosmeticMotion.isPaused(reduceMotion: reduceMotion))) { tl in
            let t: Double = heroTime ?? (reduceMotion ? 0.0 : tl.date.timeIntervalSinceReferenceDate)
            content(t)
        }
    }

    // ── Standard (static) ──

    /// Ember — dark ash ring with scattered glowing coal specks.
    private var emberBorderOverlay: some View {
        let coal = Color(red: 1.00, green: 0.50, blue: 0.16)
        let pattern: [CGFloat] = [2, 9, 1.5, 14, 2.5, 11, 1.8, 17]
        return ZStack {
            borderRing().stroke(Color(red: 0.20, green: 0.17, blue: 0.16).opacity(0.92), lineWidth: 4)
            borderRing()
                .stroke(coal.opacity(0.35), style: StrokeStyle(lineWidth: 4, lineCap: .round, dash: pattern))
                .blur(radius: 1.5)
            borderRing()
                .stroke(coal.opacity(0.95), style: StrokeStyle(lineWidth: 2.2, lineCap: .round, dash: pattern))
        }
    }

    /// Notebook — ruled-paper band: two blue rules and a red margin line.
    private var notebookBorderOverlay: some View {
        let rule = Color(red: 0.40, green: 0.58, blue: 0.86)
        return ZStack {
            borderRing().stroke(Color(red: 0.98, green: 0.96, blue: 0.90), lineWidth: 4)
            ring(1.2).stroke(rule.opacity(0.85), lineWidth: 0.7)
            ring(2.6).stroke(rule.opacity(0.85), lineWidth: 0.7)
            ring(3.6).stroke(Color(red: 0.88, green: 0.30, blue: 0.30).opacity(0.85), lineWidth: 0.8)
        }
    }

    /// Fairway (Golf) — the rough at the edge of the course.  Standard audit:
    /// the old wall was two faint dash patterns that read as a plain green
    /// line.  Now it is a dark band of rough with lighter mown stripes, fine
    /// blade ticks along its inner edge, and a white out-of-bounds stake with
    /// a red top every so often.  Still.
    private var fairwayBorderOverlay: some View {
        ZStack {
            borderRing().stroke(Color(red: 0.12, green: 0.38, blue: 0.14), lineWidth: 4)
            borderRing()
                .stroke(Color(red: 0.40, green: 0.68, blue: 0.28),
                        style: StrokeStyle(lineWidth: 4, dash: [12, 12]))
            // Blade ticks along the inner edge.
            ring(3.2)
                .stroke(Color(red: 0.70, green: 0.90, blue: 0.48).opacity(0.85),
                        style: StrokeStyle(lineWidth: 1.6, dash: [0.9, 3.1]))
            // Out-of-bounds stakes: white posts with red tops.
            borderRing()
                .stroke(Color.white,
                        style: StrokeStyle(lineWidth: 4.2, lineCap: .round, dash: [0.1, 47.9], dashPhase: -6))
            borderRing()
                .stroke(Color(red: 0.86, green: 0.14, blue: 0.14),
                        style: StrokeStyle(lineWidth: 1.9, lineCap: .round, dash: [0.1, 47.9], dashPhase: -6))
        }
    }

    /// Sunset — gold to orange to pink to purple around the ring.
    private var sunsetBorderOverlay: some View {
        borderRing()
            .stroke(AngularGradient(colors: [
                Color(red: 1.00, green: 0.80, blue: 0.30),
                Color(red: 0.98, green: 0.52, blue: 0.24),
                Color(red: 0.94, green: 0.40, blue: 0.56),
                Color(red: 0.56, green: 0.30, blue: 0.70),
                Color(red: 1.00, green: 0.80, blue: 0.30),
            ], center: .center), lineWidth: 4)
    }

    /// Citrus — a leafy green grove hedge hung with fruit: oranges, lemons
    /// and limes in turn, each with a small highlight.  Static.
    private var citrusBorderOverlay: some View {
        let period: CGFloat = 33
        func fruit(_ color: Color, _ phase: CGFloat) -> some View {
            borderRing()
                .stroke(color, style: StrokeStyle(lineWidth: 4.4, lineCap: .round,
                                                  dash: [0.1, period - 0.1], dashPhase: phase))
        }
        return ZStack {
            borderRing().stroke(Color(red: 0.18, green: 0.46, blue: 0.16), lineWidth: 4)
            // Leaf veins: short lighter ticks so the hedge reads as foliage.
            ring(1.0)
                .stroke(Color(red: 0.46, green: 0.74, blue: 0.30).opacity(0.75),
                        style: StrokeStyle(lineWidth: 1.4, lineCap: .round, dash: [3, 8]))
            fruit(Color(red: 0.98, green: 0.56, blue: 0.10), 0)
            fruit(Color(red: 1.00, green: 0.88, blue: 0.24), period / 3)
            fruit(Color(red: 0.62, green: 0.84, blue: 0.24), period * 2 / 3)
            // A highlight on every fruit.
            ring(1.2)
                .stroke(Color.white.opacity(0.70),
                        style: StrokeStyle(lineWidth: 1.1, lineCap: .round,
                                           dash: [0.1, period / 3 - 0.1], dashPhase: 0.8))
        }
    }

    /// Pastel — alternating soft segments: pink, mint, lilac, lemon.
    private var pastelBorderOverlay: some View {
        let colors: [Color] = [
            Color(red: 0.98, green: 0.74, blue: 0.82),
            Color(red: 0.70, green: 0.92, blue: 0.80),
            Color(red: 0.82, green: 0.74, blue: 0.96),
            Color(red: 0.98, green: 0.94, blue: 0.62),
        ]
        return ZStack {
            ForEach(0..<4, id: \.self) { i in
                borderRing()
                    .stroke(colors[i], style: StrokeStyle(lineWidth: 4, dash: [18, 54],
                                                          dashPhase: -CGFloat(i) * 18))
            }
        }
    }

    /// Holly — leaves along a dark green wall, with small red berries.
    private var hollyBorderOverlay: some View {
        ZStack {
            borderRing()
                .stroke(Color(red: 0.10, green: 0.50, blue: 0.24),
                        style: StrokeStyle(lineWidth: 5, lineCap: .round, dash: [7, 13]))
            borderRing()
                .stroke(Color(red: 0.36, green: 0.74, blue: 0.40).opacity(0.70),
                        style: StrokeStyle(lineWidth: 1, lineCap: .round, dash: [5, 15], dashPhase: -1))
            borderRing()
                .stroke(Color(red: 0.88, green: 0.12, blue: 0.14),
                        style: StrokeStyle(lineWidth: 3.2, lineCap: .round, dash: [0.1, 19.9], dashPhase: -12.5))
        }
    }

    /// Autumn — scattered fallen leaves in red, orange and gold.
    private var autumnBorderOverlay: some View {
        ZStack {
            borderRing()
                .stroke(Color(red: 0.80, green: 0.22, blue: 0.12),
                        style: StrokeStyle(lineWidth: 4.5, lineCap: .round, dash: [4, 21, 5, 28]))
            borderRing()
                .stroke(Color(red: 0.96, green: 0.52, blue: 0.14),
                        style: StrokeStyle(lineWidth: 4.5, lineCap: .round, dash: [5, 26, 4, 19], dashPhase: -11))
            borderRing()
                .stroke(Color(red: 0.98, green: 0.78, blue: 0.22),
                        style: StrokeStyle(lineWidth: 4, lineCap: .round, dash: [3.5, 23, 4.5, 31], dashPhase: -23))
        }
    }

    /// Lantern — small red paper lanterns hung along a dark cord.
    private var lanternBorderOverlay: some View {
        ZStack {
            borderRing().stroke(Color(red: 0.16, green: 0.08, blue: 0.06), lineWidth: 1.4)
            borderRing()
                .stroke(Color(red: 0.88, green: 0.16, blue: 0.14),
                        style: StrokeStyle(lineWidth: 6, lineCap: .round, dash: [5, 23]))
            borderRing()
                .stroke(Color(red: 1.00, green: 0.78, blue: 0.30).opacity(0.90),
                        style: StrokeStyle(lineWidth: 2.2, lineCap: .round, dash: [2, 26], dashPhase: -1.5))
        }
    }

    /// Flare (Fire set) — a wall that burns.  A charred rim under a breathing
    /// heat glow; long red flame licks creep one way round it while shorter
    /// orange tongues and yellow hearts creep the other, so the fire seems to
    /// flicker without anything moving fast.  Frozen under Reduce Motion.
    private var flareBorderOverlay: some View {
        motionClock { t in
            let lick: CGFloat = CGFloat((t * 5.0).truncatingRemainder(dividingBy: 26.0))
            let tongue: CGFloat = CGFloat((-t * 3.5).truncatingRemainder(dividingBy: 19.0))
            let breathe: Double = 0.80 + 0.20 * sin(t * 1.3)
            ZStack {
                borderRing().stroke(Color(red: 0.20, green: 0.03, blue: 0.02), lineWidth: 4)
                borderRing()
                    .stroke(Color(red: 1.00, green: 0.36, blue: 0.06).opacity(0.55 * breathe), lineWidth: 6)
                    .blur(radius: 3)
                borderRing()
                    .stroke(Color(red: 0.92, green: 0.16, blue: 0.06),
                            style: StrokeStyle(lineWidth: 4, lineCap: .round, dash: [9, 5, 5, 7], dashPhase: lick))
                ring(0.8)
                    .stroke(Color(red: 1.00, green: 0.52, blue: 0.10),
                            style: StrokeStyle(lineWidth: 2.6, lineCap: .round, dash: [5, 9, 3, 2], dashPhase: tongue))
                ring(1.4)
                    .stroke(Color(red: 1.00, green: 0.88, blue: 0.40).opacity(0.95),
                            style: StrokeStyle(lineWidth: 1.2, lineCap: .round, dash: [2.5, 16.5], dashPhase: tongue))
            }
        }
    }

    /// Breakers (Water set) — waves breaking along the wall.  Deep blue
    /// water with a sunlit inner edge; long turquoise swells roll slowly
    /// round the rim, each led by a white foam crest and trailed by a thin
    /// lace of foam.  Frozen under Reduce Motion.
    private var breakersBorderOverlay: some View {
        motionClock { t in
            let roll: CGFloat = CGFloat((-t * 6.0).truncatingRemainder(dividingBy: 30.0))
            let lace: CGFloat = CGFloat((-t * 6.0 - 7.0).truncatingRemainder(dividingBy: 30.0))
            ZStack {
                borderRing().stroke(Color(red: 0.05, green: 0.24, blue: 0.62), lineWidth: 4)
                ring(3.2).stroke(Color(red: 0.22, green: 0.62, blue: 0.94), lineWidth: 1.6)
                borderRing()
                    .stroke(Color(red: 0.50, green: 0.86, blue: 0.98).opacity(0.85),
                            style: StrokeStyle(lineWidth: 3, lineCap: .round, dash: [12, 18], dashPhase: roll))
                borderRing()
                    .stroke(Color.white,
                            style: StrokeStyle(lineWidth: 3.2, lineCap: .round, dash: [4, 26], dashPhase: roll))
                ring(2.4)
                    .stroke(Color.white.opacity(0.55),
                            style: StrokeStyle(lineWidth: 1, lineCap: .round, dash: [1.5, 3, 1.5, 24], dashPhase: lace))
            }
        }
    }

    /// Thunderhead (Storm set, id `thunderbolt`) — a wall of dark storm cloud:
    /// billows creeping slowly along it, a fine line of driving rain, and
    /// rarely a stretch of the cloud lit from inside by lightning.  Frozen and
    /// flash-free under Reduce Motion; a frozen tile shows one lit stretch.
    private var thunderboltBorderOverlay: some View {
        motionClock { t in
            let strike = StormArt.strike(t, seed: 0.87, frozen: heroTime != nil, still: reduceMotion)
            let drift: CGFloat = CGFloat((t * 1.6).truncatingRemainder(dividingBy: 46.3))
            let rainPhase: CGFloat = CGFloat((t * 4.5).truncatingRemainder(dividingBy: 10.0))
            let litAt: Double = Double(strike.id % 97) / 97.0
            ZStack {
                borderRing().stroke(Color(red: 0.13, green: 0.14, blue: 0.18), lineWidth: 4)
                borderRing()
                    .stroke(Color(red: 0.40, green: 0.42, blue: 0.48).opacity(0.90),
                            style: StrokeStyle(lineWidth: 3.2, lineCap: .round,
                                               dash: [0.1, 9, 0.1, 14, 0.1, 23], dashPhase: drift))
                ring(1.2)
                    .stroke(Color(red: 0.62, green: 0.64, blue: 0.70).opacity(0.55),
                            style: StrokeStyle(lineWidth: 1.6, lineCap: .round,
                                               dash: [0.1, 11, 0.1, 35], dashPhase: drift * 0.6 + 5))
                ring(3.0)
                    .stroke(Color(red: 0.80, green: 0.86, blue: 0.96).opacity(0.30),
                            style: StrokeStyle(lineWidth: 0.8, dash: [3, 7], dashPhase: rainPhase))
                if strike.level > 0.02 {
                    borderTrimSegment(at: litAt, length: 0.10,
                                      color: StormArt.glow.opacity(0.85 * strike.level),
                                      lineWidth: 4, blur: 2)
                }
            }
        }
    }

    /// Hardwood — wood-grain lines along the wall.
    private var hardwoodBorderOverlay: some View {
        let grain = Color(red: 0.48, green: 0.30, blue: 0.14).opacity(0.55)
        return ZStack {
            ring(1.0).stroke(grain, style: StrokeStyle(lineWidth: 0.5, dash: [40, 6, 25, 4, 60, 8]))
            ring(2.2).stroke(grain, style: StrokeStyle(lineWidth: 0.6, dash: [55, 5, 30, 9], dashPhase: -17))
            ring(3.3).stroke(grain, style: StrokeStyle(lineWidth: 0.5, dash: [33, 7, 48, 5], dashPhase: -29))
        }
    }

    // ── Rare, still ──

    /// Velvet — soft plum sheen bands.
    private var velvetBorderOverlay: some View {
        let dark = Color(red: 0.30, green: 0.08, blue: 0.30)
        let light = Color(red: 0.62, green: 0.30, blue: 0.62)
        return borderRing()
            .stroke(AngularGradient(colors: [dark, light, dark, light, dark, light, dark],
                                    center: .center), lineWidth: 4)
    }

    /// Marble — gray veining through white stone.
    private var marbleBorderOverlay: some View {
        let vein = Color(red: 0.48, green: 0.48, blue: 0.52).opacity(0.70)
        return ZStack {
            ring(1.1).stroke(vein, style: StrokeStyle(lineWidth: 0.6, dash: [30, 10, 8, 22, 45, 15]))
            ring(2.4).stroke(vein.opacity(0.6), style: StrokeStyle(lineWidth: 0.9, dash: [12, 40, 20, 28], dashPhase: -9))
            ring(3.2).stroke(vein, style: StrokeStyle(lineWidth: 0.5, dash: [50, 18, 14, 30], dashPhase: -33))
        }
    }

    /// Mahogany — polished dark wood grain with a soft shine.
    private var mahoganyBorderOverlay: some View {
        let grain = Color(red: 0.22, green: 0.07, blue: 0.04).opacity(0.70)
        return ZStack {
            ring(1.0).stroke(grain, style: StrokeStyle(lineWidth: 0.6, dash: [45, 5, 28, 6, 70, 9]))
            ring(2.6).stroke(grain, style: StrokeStyle(lineWidth: 0.7, dash: [60, 7, 35, 8], dashPhase: -21))
            ring(1.6).stroke(Color.white.opacity(0.16), lineWidth: 0.9)
        }
    }

    /// Sandstone (Ancient Temple) — a wall of cut temple blocks: terracotta
    /// strata, dark mortar joints every block, a chiseled key pattern along
    /// the middle course, and a slow band of sunlight sliding along the
    /// stone.  The stone is still; only the light moves (not under Reduce
    /// Motion).
    private var sandstoneBorderOverlay: some View {
        motionClock { t in
            ZStack {
                ring(0.7).stroke(Color(red: 0.92, green: 0.68, blue: 0.48), lineWidth: 1.4)
                ring(2.0).stroke(Color(red: 0.66, green: 0.38, blue: 0.24), lineWidth: 1.3)
                ring(3.3).stroke(Color(red: 0.94, green: 0.74, blue: 0.54), lineWidth: 1.3)
                // Chiseled key pattern on the middle course.
                ring(2.0)
                    .stroke(Color(red: 0.98, green: 0.84, blue: 0.64).opacity(0.80),
                            style: StrokeStyle(lineWidth: 0.9, dash: [2.4, 2.4, 0.9, 5.3], dashPhase: 1))
                // Mortar joints: one across the band every block.
                borderRing()
                    .stroke(Color(red: 0.34, green: 0.18, blue: 0.10).opacity(0.70),
                            style: StrokeStyle(lineWidth: 4, dash: [0.9, 21.1]))
                // Sunlight sliding slowly along the wall.
                borderTrimSegment(at: t * 0.012, length: 0.07,
                                  color: Color(red: 1.00, green: 0.93, blue: 0.74).opacity(0.38),
                                  lineWidth: 4, blur: 2.0)
            }
        }
    }

    // — Quality round: Space Traveler —
    /// Starship Hull (Space Traveler) — gunmetal hull plating: a lit upper
    /// edge and shadowed lower edge, panel seams with rivets, and small cyan
    /// running lights that glow steadily while one soft pulse travels slowly
    /// around the ship.  Under Reduce Motion the plating and lamps hold still.
    private var hullBorderOverlay: some View {
        motionClock { t in
            let lamp = Color(red: 0.30, green: 0.90, blue: 1.00)
            let breathe: Double = 0.40 + 0.15 * sin(t * 1.1)
            ZStack {
                borderRing().stroke(LinearGradient(colors: [Color(red: 0.48, green: 0.52, blue: 0.60),
                                                            Color(red: 0.22, green: 0.24, blue: 0.30)],
                                                   startPoint: .top, endPoint: .bottom), lineWidth: 4)
                ring(0.5).stroke(Color.white.opacity(0.30), lineWidth: 0.8)
                ring(3.5).stroke(Color.black.opacity(0.45), lineWidth: 0.8)
                // Panel seams and the rivets either side of each seam.
                borderRing()
                    .stroke(Color.black.opacity(0.55), style: StrokeStyle(lineWidth: 4, dash: [0.8, 27.2]))
                borderRing()
                    .stroke(Color(red: 0.74, green: 0.78, blue: 0.86).opacity(0.85),
                            style: StrokeStyle(lineWidth: 1.2, lineCap: .round, dash: [0.1, 5.9, 0.1, 21.9], dashPhase: 3.4))
                // Running lights: one lamp every other panel.
                borderRing()
                    .stroke(lamp.opacity(breathe),
                            style: StrokeStyle(lineWidth: 3.0, lineCap: .round, dash: [0.1, 55.9], dashPhase: 14))
                    .blur(radius: 1.6)
                borderRing()
                    .stroke(Color(red: 0.80, green: 0.98, blue: 1.00),
                            style: StrokeStyle(lineWidth: 1.4, lineCap: .round, dash: [0.1, 55.9], dashPhase: 14))
                borderTrimSegment(at: t * 0.030, length: 0.05,
                                  color: lamp.opacity(0.45), lineWidth: 4, blur: 2.5)
            }
        }
    }

    /// Abyss — an inner shadow so the wall looks deep, plus a faint edge glow.
    private var abyssBorderOverlay: some View {
        ZStack {
            ring(6).stroke(Color.black.opacity(0.32), lineWidth: 10).blur(radius: 4)
            ring(3.6).stroke(Color(red: 0.30, green: 0.72, blue: 1.00).opacity(0.50), lineWidth: 1)
                .blur(radius: 0.8)
        }
    }

    /// Brass — brass plate with rivets and a soft sheen.
    private var brassBorderOverlay: some View {
        let lo = Color(red: 0.64, green: 0.48, blue: 0.18)
        let hi = Color(red: 0.96, green: 0.84, blue: 0.48)
        return ZStack {
            borderRing().stroke(AngularGradient(colors: [lo, hi, lo, hi, lo], center: .center), lineWidth: 4)
            borderRing()
                .stroke(Color(red: 0.36, green: 0.26, blue: 0.08),
                        style: StrokeStyle(lineWidth: 2.8, lineCap: .round, dash: [0.1, 23.9]))
            borderRing()
                .stroke(Color(red: 1.00, green: 0.92, blue: 0.62),
                        style: StrokeStyle(lineWidth: 1.8, lineCap: .round, dash: [0.1, 23.9]))
        }
    }

    // ── Rare, gently moving ──

    /// Neon — glowing tube with a slow, gentle brightness hum.
    private var neonBorderOverlay: some View {
        motionClock { t in
            let hum: Double = 0.35 + 0.10 * sin(t * 1.2)
            let tube = Color(red: 0.10, green: 0.95, blue: 0.78)
            ZStack {
                borderRing().stroke(tube.opacity(hum), lineWidth: 7).blur(radius: 4)
                borderRing().stroke(tube, lineWidth: 2.6)
                borderRing().stroke(Color.white.opacity(0.70), lineWidth: 0.9)
            }
        }
    }

    /// Gold — polished gold with a highlight that slowly glides around.
    private var goldBorderOverlay: some View {
        motionClock { t in
            let lo = Color(red: 0.80, green: 0.60, blue: 0.18)
            let hi = Color(red: 1.00, green: 0.88, blue: 0.50)
            ZStack {
                borderRing().stroke(AngularGradient(colors: [lo, hi, lo, hi, lo], center: .center), lineWidth: 4)
                borderTrimSegment(at: t * 0.03, length: 0.08,
                                  color: Color.white.opacity(0.55), lineWidth: 4, blur: 2)
            }
        }
    }

    /// Ice (Winter) — a wall of glacier ice: blue ice capped with a line of
    /// snow on its outer edge, hairline cracks, and a row of icicles hanging
    /// in toward the play area.  Two faint glints wander slowly along it.
    private var iceBorderOverlay: some View {
        motionClock { t in
            let glint: Double = pow(max(0.0, sin(t * 0.7)), 3.0)
            let glint2: Double = pow(max(0.0, sin(t * 0.5 + 2.1)), 3.0)
            ZStack {
                borderRing().stroke(LinearGradient(colors: [Color(red: 0.84, green: 0.94, blue: 1.00),
                                                            Color(red: 0.44, green: 0.68, blue: 0.94)],
                                                   startPoint: .top, endPoint: .bottom), lineWidth: 4)
                // Hairline cracks across the ice.
                borderRing()
                    .stroke(Color(red: 0.24, green: 0.46, blue: 0.82).opacity(0.50),
                            style: StrokeStyle(lineWidth: 3.2, dash: [0.6, 13.4, 0.6, 8.4]))
                // Snow cap on the outer edge.
                ring(0.6).stroke(Color.white.opacity(0.95), lineWidth: 1.3)
                // Icicles hanging in from the inner edge, uneven lengths.
                ring(4.4)
                    .stroke(Color.white.opacity(0.85),
                            style: StrokeStyle(lineWidth: 2.4, dash: [1.2, 6, 0.8, 11, 1.4, 9]))
                ring(5.6)
                    .stroke(Color(red: 0.86, green: 0.95, blue: 1.00).opacity(0.75),
                            style: StrokeStyle(lineWidth: 1.6, dash: [0.7, 16.2, 0.7, 20.6], dashPhase: -0.25))
                borderTrimSegment(at: t * 0.025, length: 0.03,
                                  color: Color.white.opacity(0.85 * glint), lineWidth: 4, blur: 1.5)
                borderTrimSegment(at: 0.55 - t * 0.018, length: 0.025,
                                  color: Color.white.opacity(0.70 * glint2), lineWidth: 4, blur: 1.5)
            }
        }
    }

    /// Cloud — a puffy cloud edge that drifts very slowly.
    private var cloudBorderOverlay: some View {
        motionClock { t in
            let drift = CGFloat((t * 2.0).truncatingRemainder(dividingBy: 22.0))
            ZStack {
                borderRing()
                    .stroke(Color.white.opacity(0.85),
                            style: StrokeStyle(lineWidth: 6, lineCap: .round, dash: [9, 3, 6, 4], dashPhase: drift))
                borderRing()
                    .stroke(Color(red: 0.86, green: 0.92, blue: 1.0).opacity(0.65),
                            style: StrokeStyle(lineWidth: 4.5, lineCap: .round, dash: [5, 7], dashPhase: -drift * 0.75))
            }
        }
    }

    /// Tide (Ocean) — the tide line on a beach.  Standard audit: the old wall
    /// was a thin row of white dashes, hard to tell from Breakers.  Now the
    /// band is wet sand on the inside and teal water on the outside; the
    /// water's reach creeps in and out on a 9-second breath, led by a white
    /// line of foam with a little lace behind it, and leaves a darker damp
    /// strip where it has just been.  Frozen at mid-tide under Reduce Motion.
    private var tideBorderOverlay: some View {
        motionClock { t in
            let reach: CGFloat = 2.2 + 0.8 * CGFloat(sin(t * 2.0 * .pi / 9.0))
            ZStack {
                borderRing().stroke(Color(red: 0.86, green: 0.78, blue: 0.58), lineWidth: 4)
                // Damp sand up to the high-water mark.
                ring(1.6).stroke(Color(red: 0.62, green: 0.54, blue: 0.40).opacity(0.75), lineWidth: 3.2)
                // The water, from the screen edge in to its present reach.
                ring(reach / 2).stroke(Color(red: 0.10, green: 0.52, blue: 0.62), lineWidth: reach)
                ring(0.5).stroke(Color(red: 0.04, green: 0.30, blue: 0.44), lineWidth: 1.0)
                // Foam at the water's edge, with lace just behind it.
                ring(reach).stroke(Color.white.opacity(0.92), lineWidth: 0.9)
                ring(max(0.4, reach - 0.9))
                    .stroke(Color.white.opacity(0.50),
                            style: StrokeStyle(lineWidth: 0.8, lineCap: .round, dash: [2, 5, 1, 7]))
            }
        }
    }

    /// Rose (Bloom) — a briar hedge in flower.  Standard audit: this wall had
    /// no drawing at all, only a flat pink line.  Now it is a dark green
    /// hedge with lighter leaves, pale thorns along the inner edge, a full
    /// pink rose with a deep heart every so often and a small bud between
    /// each pair.  Still.
    private var roseBorderOverlay: some View {
        let period: CGFloat = 42
        return ZStack {
            borderRing().stroke(Color(red: 0.13, green: 0.34, blue: 0.17), lineWidth: 4)
            borderRing()
                .stroke(Color(red: 0.34, green: 0.60, blue: 0.30),
                        style: StrokeStyle(lineWidth: 2.6, lineCap: .round, dash: [5, 9]))
            // Thorns.
            ring(3.3)
                .stroke(Color(red: 0.90, green: 0.86, blue: 0.70).opacity(0.80),
                        style: StrokeStyle(lineWidth: 1.2, dash: [0.8, 6.2]))
            // Buds between the blooms.
            borderRing()
                .stroke(Color(red: 0.98, green: 0.72, blue: 0.80),
                        style: StrokeStyle(lineWidth: 2.6, lineCap: .round,
                                           dash: [0.1, period - 0.1], dashPhase: -period / 2))
            // Blooms: outer petals, inner petals, heart.
            borderRing()
                .stroke(Color(red: 0.96, green: 0.52, blue: 0.68),
                        style: StrokeStyle(lineWidth: 5.2, lineCap: .round, dash: [0.1, period - 0.1]))
            borderRing()
                .stroke(Color(red: 0.84, green: 0.26, blue: 0.46),
                        style: StrokeStyle(lineWidth: 3.2, lineCap: .round, dash: [0.1, period - 0.1]))
            borderRing()
                .stroke(Color(red: 0.46, green: 0.06, blue: 0.20),
                        style: StrokeStyle(lineWidth: 1.4, lineCap: .round, dash: [0.1, period - 0.1]))
        }
    }

    /// Phantom — translucent wall with faint ghostly wisps drifting.
    private var phantomBorderOverlay: some View {
        motionClock { t in
            ZStack {
                borderRing().stroke(Color.black.opacity(0.28), lineWidth: 4)
                ForEach(0..<3, id: \.self) { k in
                    let breathe: Double = 0.30 + 0.15 * sin(t * 0.9 + Double(k) * 2.1)
                    borderTrimSegment(at: t * 0.02 + Double(k) / 3.0, length: 0.05,
                                      color: Color(red: 0.86, green: 1.0, blue: 0.92).opacity(breathe),
                                      lineWidth: 5, blur: 3)
                }
            }
        }
    }

    /// Amethyst — crystal facets that catch light as a glint passes.
    private var amethystBorderOverlay: some View {
        motionClock { t in
            ZStack {
                borderRing()
                    .stroke(Color(red: 0.72, green: 0.54, blue: 0.96),
                            style: StrokeStyle(lineWidth: 4, dash: [10, 12]))
                borderRing()
                    .stroke(Color(red: 0.38, green: 0.20, blue: 0.62),
                            style: StrokeStyle(lineWidth: 4, dash: [2, 20], dashPhase: -10))
                borderTrimSegment(at: t * 0.035, length: 0.025,
                                  color: Color.white.opacity(0.80), lineWidth: 4, blur: 1)
            }
        }
    }

    /// Chrome — mirror gradient with a gliding reflection.
    private var chromeBorderOverlay: some View {
        motionClock { t in
            let a = Color(red: 0.52, green: 0.55, blue: 0.60)
            let b = Color(red: 0.96, green: 0.97, blue: 1.00)
            ZStack {
                borderRing().stroke(AngularGradient(colors: [a, b, a, b, a, b, a], center: .center), lineWidth: 4)
                borderTrimSegment(at: t * 0.045, length: 0.12,
                                  color: Color.white.opacity(0.60), lineWidth: 4, blur: 2)
                borderTrimSegment(at: t * 0.045 + 0.5, length: 0.06,
                                  color: Color.black.opacity(0.25), lineWidth: 4, blur: 2)
            }
        }
    }

}

/// A goal skin, drawn exactly as on the game screen.  Size it with `.frame`.
struct GoalSkinView: View {
    let goal: GoalSkin
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.cosmeticMotion) private var cosmeticMotion
    /// A frozen Shop tile's hero instant (see CosmeticTileMotion).
    @Environment(\.cosmeticHeroTime) private var heroTime

    @ViewBuilder
    var body: some View {
        switch goal {
        case .target:      simpleBullseyeTarget
        case .archery:     archeryTargetGoal
        case .holeInOne:   holeInOneGoal
        case .tractorBeam: tractorBeamGoal
        case .inferno:     infernoGoal
        case .halo:        heavensHaloGoal
        case .doodle:      doodleGoal
        case .soccerNet:   soccerNetGoal
        case .galaxy:      galaxyGoal
        case .crystal:     crystalGoal
        case .flame:       flameGoal
        case .blossom:     blossomGoal
        case .mosaic:      mosaicGoal
        case .ripple:      rippleGoal
        case .comet:       cometGoal
        case .neon:        neonGoal
        case .eclipse:     eclipseGoal
        case .plasma:      plasmaGoal
        case .mirage:      mirageGoal
        case .prism:       prismGoal
        case .obsidian:    obsidianGoal
        case .quasar:      quasarGoal
        case .citrusSlice: citrusSliceGoal
        case .slate:
            bandedTargetGoal(goal.targetBands ?? [])
        case .ember, .meadow, .bullion,
             .amethyst, .candy, .vortex, .wormhole:
            themedStandardGoal(goal)
        case .thunderRing: stormEyeGoal        // Storm set ("Storm Eye")
        case .scribble:    scribbleGoal        // Sketchbook
        case .aurora:      auroraGoal
        // ── Quality round: Haunted ──
        case .pentagram:   pentagramGoal
        // ── Nature, Fire, Water (quality round) ──
        case .leafWreath:  leafWreathGoal
        case .treeStump:   treeStumpGoal      // Nature (owner request)
        case .flameRing:   flameRingGoal
        case .whirlpool:   whirlpoolGoal
        // — Quality round: Winter / Champion —
        case .frost:         frostGoal
        case .winnersCircle: winnersCircleGoal
        // — Standard audit: Nightclub —
        case .vinyl:         vinylGoal
        default:           rainbowHole   // .rainbow + any future goal
        }
    }

    /// Default goal renderer — a classic archery target.  Five concentric
    /// bands (white → black → blue → red → yellow bullseye) using
    /// approximately FITA-standard colours, with a faint top-left
    /// highlight for depth and a slow breath-scale so the target feels
    /// alive without being noisy.  Static, no particles — distinct from
    /// the other goal skins which all share the `rainbowHole` Canvas.
    /// Default goal renderer — a clean 3-ring bullseye (red / white /
    /// red) with the same gentle breath scale as the FITA archery
    /// target.  Reads instantly even at small sizes — the simplest
    /// possible "shoot for this" cue for new players.
    private var simpleBullseyeTarget: some View {
        TimelineView(.animation(minimumInterval: cosmeticMotion.frameInterval(nil), paused: cosmeticMotion.isPaused(reduceMotion: reduceMotion))) { timeline in
            Canvas { ctx, size in
                let t: Double       = (heroTime ?? timeline.date.timeIntervalSinceReferenceDate)
                let breathe = 1.0 + sin(t * 1.3) * 0.025
                let cx      = size.width  / 2
                let cy      = size.height / 2
                let maxR    = min(size.width, size.height) / 2 * 0.95 * breathe

                // Three bands, outer to inner.  Red border / white mid /
                // red bullseye — same red on both ends so the whole
                // shape reads as a single recognisable target.
                let bands: [(fraction: Double, color: Color)] = [
                    (1.00, Color(red: 0.85, green: 0.12, blue: 0.18)),   // outer red
                    (0.70, Color.white),                                  // middle white
                    (0.35, Color(red: 0.85, green: 0.12, blue: 0.18)),   // inner red bullseye
                ]
                for band in bands {
                    let r = maxR * band.fraction
                    ctx.fill(
                        Path(ellipseIn: CGRect(x: cx - r, y: cy - r,
                                               width: r * 2, height: r * 2)),
                        with: .color(band.color)
                    )
                }

                // Outer dark rim — defines the shape against any background.
                ctx.stroke(
                    Path(ellipseIn: CGRect(x: cx - maxR, y: cy - maxR,
                                           width: maxR * 2, height: maxR * 2)),
                    with: .color(Color.black.opacity(0.55)),
                    lineWidth: 1.4
                )
                // Band dividers — keep the rings legible at every size.
                for band in bands.dropFirst() {
                    let r = maxR * band.fraction
                    ctx.stroke(
                        Path(ellipseIn: CGRect(x: cx - r, y: cy - r,
                                               width: r * 2, height: r * 2)),
                        with: .color(Color.black.opacity(0.30)),
                        lineWidth: 0.7
                    )
                }

                // Soft top-left highlight — subtle depth.
                ctx.fill(
                    Path(ellipseIn: CGRect(x: cx - maxR, y: cy - maxR,
                                           width: maxR * 2, height: maxR * 2)),
                    with: .radialGradient(
                        Gradient(colors: [Color.white.opacity(0.18), .clear]),
                        center: CGPoint(x: cx - maxR * 0.30, y: cy - maxR * 0.30),
                        startRadius: 0,
                        endRadius: maxR * 0.95
                    )
                )
            }
        }
    }

    /// Citrus Slice (Citrus set) — a cut citrus wheel seen from above: orange
    /// rind, pale pith, ten juicy segments, and a deep amber cup at the
    /// center where the ball finishes.  The wheel turns very slowly (one
    /// turn in about fifty seconds); it is still under Reduce Motion.
    private var citrusSliceGoal: some View {
        TimelineView(.animation(minimumInterval: cosmeticMotion.frameInterval(1.0 / 20.0),
                                paused: reduceMotion || cosmeticMotion.isPaused(reduceMotion: reduceMotion))) { timeline in
            Canvas { ctx, size in
                let t: Double = heroTime ?? (reduceMotion ? 0.0 : timeline.date.timeIntervalSinceReferenceDate)
                let spin: Double = t.truncatingRemainder(dividingBy: 3600) * 0.12
                let cx: CGFloat = size.width / 2
                let cy: CGFloat = size.height / 2
                let R: CGFloat = min(size.width, size.height) / 2 * 0.95
                let c = CGPoint(x: cx, y: cy)
                func disc(_ r: CGFloat) -> Path {
                    Path(ellipseIn: CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2))
                }
                func polar(_ a: Double, _ r: CGFloat) -> CGPoint {
                    CGPoint(x: cx + CGFloat(cos(a)) * r, y: cy + CGFloat(sin(a)) * r)
                }
                // Rind, then pith.
                ctx.fill(disc(R), with: .radialGradient(Gradient(colors: [
                    Color(red: 1.00, green: 0.66, blue: 0.14), Color(red: 0.92, green: 0.46, blue: 0.06)]),
                    center: c, startRadius: R * 0.80, endRadius: R))
                ctx.fill(disc(R * 0.89), with: .color(Color(red: 1.00, green: 0.96, blue: 0.84)))
                // Flesh.
                let fleshR: CGFloat = R * 0.82
                ctx.fill(disc(fleshR), with: .radialGradient(Gradient(colors: [
                    Color(red: 1.00, green: 0.84, blue: 0.30), Color(red: 0.99, green: 0.62, blue: 0.12)]),
                    center: c, startRadius: R * 0.10, endRadius: fleshR))
                let segments = 10
                for k in 0..<segments {
                    let a0: Double = spin + Double(k) / Double(segments) * .pi * 2
                    let a1: Double = a0 + .pi * 2 / Double(segments)
                    let am: Double = (a0 + a1) / 2
                    // Juice vesicles: three short pale strokes fanning out in each segment.
                    for j in 0..<3 {
                        let aa: Double = am + (Double(j) - 1) * 0.16
                        var v = Path()
                        v.move(to: polar(aa, fleshR * 0.42))
                        v.addLine(to: polar(aa, fleshR * 0.86))
                        ctx.stroke(v, with: .color(Color(red: 1.0, green: 0.93, blue: 0.62).opacity(0.55)),
                                   style: StrokeStyle(lineWidth: max(0.6, R * 0.03), lineCap: .round))
                    }
                    // Membrane between segments.
                    var mem = Path()
                    mem.move(to: polar(a0, R * 0.20))
                    mem.addLine(to: polar(a0, fleshR))
                    ctx.stroke(mem, with: .color(Color(red: 1.00, green: 0.96, blue: 0.84)),
                               style: StrokeStyle(lineWidth: max(1, R * 0.045), lineCap: .round))
                }
                // Rind edge and a soft top-left gloss.
                ctx.stroke(disc(R), with: .color(Color(red: 0.70, green: 0.32, blue: 0.04)), lineWidth: max(1, R * 0.03))
                ctx.fill(Path(ellipseIn: CGRect(x: cx - R * 0.66, y: cy - R * 0.74, width: R * 0.70, height: R * 0.44)),
                         with: .radialGradient(Gradient(colors: [Color.white.opacity(0.26), Color.clear]),
                                               center: CGPoint(x: cx - R * 0.34, y: cy - R * 0.52),
                                               startRadius: 0, endRadius: R * 0.44))
                // The center cup: where the ball lands.
                ctx.fill(disc(R * 0.27), with: .color(Color(red: 1.00, green: 0.96, blue: 0.84)))
                ctx.fill(disc(R * 0.21), with: .radialGradient(Gradient(colors: [
                    Color(red: 0.36, green: 0.14, blue: 0.02), Color(red: 0.78, green: 0.38, blue: 0.06)]),
                    center: c, startRadius: 0, endRadius: R * 0.21))
            }
        }
    }

    /// The Standard themed goals, drawn to match their names.  Standard, so
    /// static: no timeline, nothing moves (in play, tiles or Reduce Motion).
    /// Every one keeps a clear round center where the ball finishes, ringed
    /// by a defined rim, so it still reads as a goal and never as a pit.
    private func themedStandardGoal(_ goal: GoalSkin) -> some View {
        Canvas { ctx, size in
            let cx = size.width / 2, cy = size.height / 2
            let R: CGFloat = min(size.width, size.height) / 2 * 0.95
            let c = CGPoint(x: cx, y: cy)
            func disc(_ r: CGFloat) -> Path {
                Path(ellipseIn: CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2))
            }
            func polar(_ a: Double, _ r: CGFloat) -> CGPoint {
                CGPoint(x: cx + CGFloat(cos(a)) * r, y: cy + CGFloat(sin(a)) * r)
            }

            switch goal {
            case .frost:
                // Icy disc, a ring of frost-crystal spikes, a bright icy center.
                ctx.fill(disc(R), with: .radialGradient(Gradient(colors: [
                    Color(red: 0.86, green: 0.95, blue: 1.0), Color(red: 0.46, green: 0.74, blue: 0.96),
                    Color(red: 0.16, green: 0.40, blue: 0.72)]), center: c, startRadius: 0, endRadius: R))
                for k in 0..<12 {
                    let a: Double = Double(k) / 12 * .pi * 2
                    var spike = Path()
                    spike.move(to: polar(a - 0.13, R * 0.52))
                    spike.addLine(to: polar(a, R * 0.96))
                    spike.addLine(to: polar(a + 0.13, R * 0.52))
                    spike.closeSubpath()
                    ctx.fill(spike, with: .color(Color.white.opacity(0.78)))
                    ctx.stroke(spike, with: .color(Color(red: 0.55, green: 0.80, blue: 1.0)), lineWidth: 0.6)
                    for sgn in [-1.0, 1.0] {
                        var br = Path()
                        br.move(to: polar(a, R * 0.80))
                        br.addLine(to: polar(a + sgn * 0.16, R * 0.88))
                        ctx.stroke(br, with: .color(Color.white.opacity(0.85)), lineWidth: max(0.6, R * 0.025))
                    }
                }
                ctx.fill(disc(R * 0.34), with: .radialGradient(Gradient(colors: [.white,
                    Color(red: 0.80, green: 0.93, blue: 1.0)]), center: c, startRadius: 0, endRadius: R * 0.34))
                ctx.stroke(disc(R * 0.34), with: .color(Color(red: 0.30, green: 0.60, blue: 0.92)), lineWidth: max(1, R * 0.04))

            case .ember:
                // Dark ash rings, glowing coal specks, a hot orange core.
                ctx.fill(disc(R), with: .radialGradient(Gradient(colors: [
                    Color(red: 0.30, green: 0.27, blue: 0.26), Color(red: 0.16, green: 0.14, blue: 0.14)]),
                    center: c, startRadius: 0, endRadius: R))
                for f: CGFloat in [0.86, 0.68] {
                    ctx.stroke(disc(R * f), with: .color(Color(red: 0.45, green: 0.42, blue: 0.40).opacity(0.6)),
                               lineWidth: max(1, R * 0.05))
                }
                var glow = ctx
                glow.blendMode = .plusLighter
                for k in 0..<18 {
                    let a: Double = Double(k) * 2.399                       // golden-angle scatter
                    let spread: Double = Double((k * 37) % 17) / 17.0
                    let p = polar(a, R * CGFloat(0.48 + 0.42 * spread))
                    let sz: CGFloat = R * CGFloat(0.035 + 0.03 * Double(k % 3))
                    glow.fill(Path(ellipseIn: CGRect(x: p.x - sz * 2, y: p.y - sz * 2, width: sz * 4, height: sz * 4)),
                              with: .radialGradient(Gradient(colors: [Color(red: 1, green: 0.45, blue: 0.10).opacity(0.7), .clear]),
                                                    center: p, startRadius: 0, endRadius: sz * 2))
                    glow.fill(Path(ellipseIn: CGRect(x: p.x - sz, y: p.y - sz, width: sz * 2, height: sz * 2)),
                              with: .color(Color(red: 1, green: 0.70, blue: 0.30)))
                }
                ctx.fill(disc(R * 0.40), with: .radialGradient(Gradient(colors: [
                    Color(red: 1, green: 0.95, blue: 0.60), Color(red: 1, green: 0.55, blue: 0.12),
                    Color(red: 0.70, green: 0.15, blue: 0.05)]), center: c, startRadius: 0, endRadius: R * 0.40))

            case .meadow:
                // Grass ring with daisies around a deep-green hole.
                ctx.fill(disc(R), with: .radialGradient(Gradient(colors: [
                    Color(red: 0.52, green: 0.80, blue: 0.36), Color(red: 0.26, green: 0.56, blue: 0.20)]),
                    center: c, startRadius: 0, endRadius: R))
                for k in 0..<28 {
                    let a: Double = Double(k) / 28 * .pi * 2 + 0.05 * Double(k % 3)
                    var blade = Path()
                    blade.move(to: polar(a, R * 0.80))
                    blade.addQuadCurve(to: polar(a + 0.06, R * 0.98), control: polar(a - 0.04, R * 0.92))
                    ctx.stroke(blade, with: .color(Color(red: 0.16, green: 0.44, blue: 0.14)), lineWidth: max(0.8, R * 0.03))
                }
                for k in 0..<8 {
                    let a: Double = Double(k) / 8 * .pi * 2 + 0.2
                    let p = polar(a, R * 0.64)
                    let pr: CGFloat = R * 0.085
                    for q in 0..<5 {
                        let pa: Double = Double(q) / 5 * .pi * 2
                        let pp = CGPoint(x: p.x + CGFloat(cos(pa)) * pr, y: p.y + CGFloat(sin(pa)) * pr)
                        ctx.fill(Path(ellipseIn: CGRect(x: pp.x - pr * 0.65, y: pp.y - pr * 0.65,
                                                        width: pr * 1.3, height: pr * 1.3)), with: .color(.white))
                    }
                    ctx.fill(Path(ellipseIn: CGRect(x: p.x - pr * 0.6, y: p.y - pr * 0.6, width: pr * 1.2, height: pr * 1.2)),
                             with: .color(Color(red: 1.0, green: 0.82, blue: 0.20)))
                }
                ctx.fill(disc(R * 0.34), with: .radialGradient(Gradient(colors: [
                    Color(red: 0.06, green: 0.22, blue: 0.08), Color(red: 0.12, green: 0.36, blue: 0.14)]),
                    center: c, startRadius: 0, endRadius: R * 0.34))
                ctx.stroke(disc(R * 0.34), with: .color(Color(red: 0.95, green: 0.96, blue: 0.84)), lineWidth: max(1, R * 0.04))

            case .bullion:
                // Stamped gold-coin rim with reeding, a ring of gold bars, a recessed center.
                ctx.fill(disc(R), with: .linearGradient(Gradient(colors: [
                    Color(red: 1.0, green: 0.90, blue: 0.55), Color(red: 0.86, green: 0.64, blue: 0.18),
                    Color(red: 0.60, green: 0.42, blue: 0.10)]),
                    startPoint: CGPoint(x: cx - R, y: cy - R), endPoint: CGPoint(x: cx + R, y: cy + R)))
                for k in 0..<48 {
                    let a: Double = Double(k) / 48 * .pi * 2
                    var tick = Path()
                    tick.move(to: polar(a, R * 0.88))
                    tick.addLine(to: polar(a, R * 0.99))
                    ctx.stroke(tick, with: .color(Color(red: 0.50, green: 0.34, blue: 0.08).opacity(0.7)), lineWidth: max(0.6, R * 0.02))
                }
                ctx.fill(disc(R * 0.86), with: .radialGradient(Gradient(colors: [
                    Color(red: 0.99, green: 0.88, blue: 0.50), Color(red: 0.90, green: 0.70, blue: 0.24)]),
                    center: polar(-2.3, R * 0.3), startRadius: 0, endRadius: R))
                ctx.stroke(disc(R * 0.86), with: .color(Color(red: 0.55, green: 0.38, blue: 0.08)), lineWidth: max(1, R * 0.03))
                for k in 0..<6 {
                    let a: Double = Double(k) / 6 * .pi * 2 - .pi / 2
                    let p = polar(a, R * 0.58)
                    let bw: CGFloat = R * 0.30
                    let bh: CGFloat = R * 0.15
                    var bar = ctx
                    bar.translateBy(x: p.x, y: p.y)
                    bar.rotate(by: .radians(a + .pi / 2))
                    var ingot = Path()
                    ingot.move(to: CGPoint(x: -bw / 2, y: bh / 2))
                    ingot.addLine(to: CGPoint(x: bw / 2, y: bh / 2))
                    ingot.addLine(to: CGPoint(x: bw * 0.36, y: -bh / 2))
                    ingot.addLine(to: CGPoint(x: -bw * 0.36, y: -bh / 2))
                    ingot.closeSubpath()
                    bar.fill(ingot, with: .linearGradient(Gradient(colors: [
                        Color(red: 1.0, green: 0.93, blue: 0.62), Color(red: 0.80, green: 0.58, blue: 0.14)]),
                        startPoint: CGPoint(x: 0, y: -bh / 2), endPoint: CGPoint(x: 0, y: bh / 2)))
                    bar.stroke(ingot, with: .color(Color(red: 0.50, green: 0.34, blue: 0.08)), lineWidth: 0.7)
                }
                // Beaded ring just inside the reeded edge, like a struck coin.
                for k in 0..<36 {
                    let a: Double = Double(k) / 36 * .pi * 2
                    let bp = polar(a, R * 0.795)
                    let br: CGFloat = max(0.6, R * 0.022)
                    ctx.fill(Path(ellipseIn: CGRect(x: bp.x - br, y: bp.y - br, width: br * 2, height: br * 2)),
                             with: .color(Color(red: 1.0, green: 0.95, blue: 0.70).opacity(0.85)))
                }
                // The treasury door at the center: a dark recessed well with a
                // bright double rim, where the ball finishes.
                ctx.fill(disc(R * 0.33), with: .color(Color(red: 1.0, green: 0.90, blue: 0.54)))
                ctx.stroke(disc(R * 0.33), with: .color(Color(red: 0.50, green: 0.34, blue: 0.08)), lineWidth: max(0.8, R * 0.025))
                ctx.fill(disc(R * 0.27), with: .radialGradient(Gradient(colors: [
                    Color(red: 0.24, green: 0.15, blue: 0.03), Color(red: 0.62, green: 0.43, blue: 0.11)]),
                    center: c, startRadius: 0, endRadius: R * 0.27))
                ctx.stroke(disc(R * 0.27), with: .color(Color(red: 1.0, green: 0.88, blue: 0.50)), lineWidth: max(1, R * 0.03))
                // Four small glints on the bars' lit corners.
                for k in 0..<4 {
                    let a: Double = Double(k) / 4 * .pi * 2 - 2.2
                    let gp = polar(a, R * 0.64)
                    let gl: CGFloat = R * 0.07
                    var star = Path()
                    star.move(to: CGPoint(x: gp.x - gl, y: gp.y)); star.addLine(to: CGPoint(x: gp.x + gl, y: gp.y))
                    star.move(to: CGPoint(x: gp.x, y: gp.y - gl)); star.addLine(to: CGPoint(x: gp.x, y: gp.y + gl))
                    ctx.stroke(star, with: .color(Color.white.opacity(0.80)),
                               style: StrokeStyle(lineWidth: max(0.6, R * 0.02), lineCap: .round))
                }

            case .amethyst:
                // Gray rock rim, purple crystal points facing inward, a dark geode center.
                ctx.fill(disc(R), with: .color(Color(red: 0.42, green: 0.40, blue: 0.44)))
                ctx.fill(disc(R * 0.86), with: .color(Color(red: 0.22, green: 0.10, blue: 0.36)))
                for k in 0..<10 {
                    let a: Double = Double(k) / 10 * .pi * 2
                    let tip = polar(a, R * 0.40)
                    let mid = polar(a, R * 0.86)
                    var left = Path()
                    left.move(to: polar(a - 0.30, R * 0.86))
                    left.addLine(to: tip)
                    left.addLine(to: mid)
                    left.closeSubpath()
                    var right = Path()
                    right.move(to: polar(a + 0.30, R * 0.86))
                    right.addLine(to: tip)
                    right.addLine(to: mid)
                    right.closeSubpath()
                    ctx.fill(left, with: .color(Color(red: 0.74, green: 0.52, blue: 0.98)))
                    ctx.fill(right, with: .color(Color(red: 0.50, green: 0.26, blue: 0.82)))
                    ctx.stroke(left, with: .color(Color(red: 0.90, green: 0.82, blue: 1.0).opacity(0.6)), lineWidth: 0.5)
                }
                ctx.fill(disc(R * 0.36), with: .radialGradient(Gradient(colors: [
                    Color(red: 0.10, green: 0.04, blue: 0.18), Color(red: 0.30, green: 0.14, blue: 0.48)]),
                    center: c, startRadius: 0, endRadius: R * 0.36))
                ctx.stroke(disc(R * 0.36), with: .color(Color(red: 0.86, green: 0.80, blue: 0.98)), lineWidth: max(1, R * 0.035))

            case .candy:
                // Peppermint: a hard candy seen from above.  Red and white
                // stripes spiral in to a white center ringed in red (the
                // target); the stripes are shaded like a domed sweet, with a
                // darker bevel at the rim and one glossy band of light, so it
                // reads as candy and not a flat pinwheel.  Still.
                ctx.fill(disc(R), with: .color(Color(red: 0.99, green: 0.97, blue: 0.96)))
                let arms = 8
                let steps = 14
                let stripe = Color(red: 0.88, green: 0.12, blue: 0.20)
                for k in stride(from: 0, to: arms, by: 2) {
                    let a0: Double = Double(k) / Double(arms) * .pi * 2
                    let a1: Double = Double(k + 1) / Double(arms) * .pi * 2
                    var wedge = Path()
                    wedge.move(to: c)
                    for j in 0...steps {
                        let u: Double = Double(j) / Double(steps)
                        wedge.addLine(to: polar(a0 + u * 1.3, R * CGFloat(u)))
                    }
                    for j in stride(from: steps, through: 0, by: -1) {
                        let u: Double = Double(j) / Double(steps)
                        wedge.addLine(to: polar(a1 + u * 1.3, R * CGFloat(u)))
                    }
                    wedge.closeSubpath()
                    ctx.fill(wedge, with: .radialGradient(Gradient(colors: [
                        Color(red: 0.96, green: 0.22, blue: 0.30), stripe,
                        Color(red: 0.62, green: 0.05, blue: 0.12)]),
                        center: polar(-2.3, R * 0.30), startRadius: 0, endRadius: R * 1.25))
                }
                // Domed shading: darker toward the rim, a bevel line on the edge.
                ctx.fill(disc(R), with: .radialGradient(Gradient(stops: [
                    .init(color: .clear, location: 0.60),
                    .init(color: Color(red: 0.30, green: 0.02, blue: 0.08).opacity(0.34), location: 1.0)]),
                    center: c, startRadius: 0, endRadius: R))
                ctx.stroke(disc(R * 0.975), with: .color(Color(red: 0.50, green: 0.04, blue: 0.10).opacity(0.70)),
                           lineWidth: max(1, R * 0.05))
                // The center: a white well, ringed in red, with a soft inner shadow.
                ctx.fill(disc(R * 0.27), with: .radialGradient(Gradient(colors: [
                    .white, Color(red: 0.94, green: 0.90, blue: 0.90)]),
                    center: polar(-2.3, R * 0.08), startRadius: 0, endRadius: R * 0.27))
                ctx.stroke(disc(R * 0.27), with: .color(stripe), lineWidth: max(1, R * 0.055))
                ctx.stroke(disc(R * 0.225), with: .color(Color(red: 0.40, green: 0.10, blue: 0.14).opacity(0.22)),
                           lineWidth: max(0.6, R * 0.03))
                // One glossy band of light across the upper left.
                var gloss = Path()
                gloss.addArc(center: c, radius: R * 0.74, startAngle: .degrees(198), endAngle: .degrees(262),
                             clockwise: false)
                ctx.stroke(gloss, with: .color(Color.white.opacity(0.42)),
                           style: StrokeStyle(lineWidth: max(1.2, R * 0.09), lineCap: .round))

            case .vortex:
                // Static spiral arms curling into a bright center.
                let stops: [Color] = goal.portalStops ?? [.black, .white]
                ctx.fill(disc(R), with: .radialGradient(Gradient(colors: Array(stops.reversed())),
                                                        center: c, startRadius: 0, endRadius: R))
                for k in 0..<4 {
                    let a0: Double = Double(k) / 4 * .pi * 2
                    var arm = Path()
                    for j in 0...24 {
                        let u: Double = Double(j) / 24                       // 0 rim … 1 center
                        let rr: CGFloat = R * CGFloat(0.95 * (1 - u) + 0.08 * u)
                        let p = polar(a0 + u * 3.4, rr)
                        if j == 0 { arm.move(to: p) } else { arm.addLine(to: p) }
                    }
                    ctx.stroke(arm, with: .color(Color(red: 0.55, green: 0.90, blue: 1.0).opacity(0.75)),
                               style: StrokeStyle(lineWidth: max(1.2, R * 0.08), lineCap: .round, lineJoin: .round))
                }
                ctx.fill(disc(R * 0.24), with: .radialGradient(Gradient(colors: [.white, Color(red: 0.55, green: 0.90, blue: 1.0).opacity(0)]),
                                                               center: c, startRadius: 0, endRadius: R * 0.24))

            case .wormhole:
                // Rings in perspective, stepping toward an off-center vanishing point.
                let stops: [Color] = goal.portalStops ?? [.black, .white]
                ctx.fill(disc(R), with: .color(stops.first ?? .black))
                let vp = CGPoint(x: cx + R * 0.12, y: cy - R * 0.10)
                for k in 0..<8 {
                    let a: Double = Double(k) / 8 * .pi * 2
                    var line = Path()
                    line.move(to: polar(a, R * 0.95))
                    line.addLine(to: vp)
                    ctx.stroke(line, with: .color((stops.dropFirst().first ?? .purple).opacity(0.45)), lineWidth: 0.7)
                }
                let rings = 7
                for i in 0..<rings {
                    let shrink: Double = pow(0.70, Double(i))
                    let rr: CGFloat = R * CGFloat(0.95 * shrink)
                    let ox: CGFloat = cx + (vp.x - cx) * CGFloat(1 - shrink)
                    let oy: CGFloat = cy + (vp.y - cy) * CGFloat(1 - shrink)
                    let idx: Int = min(stops.count - 1, i * stops.count / rings)
                    let ring = Path(ellipseIn: CGRect(x: ox - rr, y: oy - rr * 0.92, width: rr * 2, height: rr * 1.84))
                    ctx.stroke(ring, with: .color(stops[idx].opacity(0.9)), lineWidth: max(1, rr * 0.12))
                }
                let cr: CGFloat = R * 0.18
                ctx.fill(Path(ellipseIn: CGRect(x: vp.x - cr, y: vp.y - cr, width: cr * 2, height: cr * 2)),
                         with: .radialGradient(Gradient(colors: [.white, (stops.last ?? .white).opacity(0)]),
                                               center: vp, startRadius: 0, endRadius: cr))


            default:
                ctx.fill(disc(R), with: .color(.gray))
            }
            // Shared dark outer rim so every goal reads as a defined target.
            ctx.stroke(disc(R), with: .color(Color.black.opacity(0.55)), lineWidth: 1.4)
        }
        .clipShape(Circle())
    }

    // MARK: Quality round — Nature, Fire and Water goals

    /// Clock for the Fire and Water goals: paused outright under Reduce
    /// Motion (even in play), frozen on the tile's hero instant in a still
    /// Shop tile, and capped at 24 fps.
    private func elementGoalClock<V: View>(@ViewBuilder _ content: @escaping (Double) -> V) -> some View {
        TimelineView(.animation(minimumInterval: cosmeticMotion.frameInterval(1.0 / 24.0),
                                paused: reduceMotion || cosmeticMotion.isPaused(reduceMotion: reduceMotion))) { tl in
            let t: Double = heroTime ?? (reduceMotion ? 0.0 : tl.date.timeIntervalSinceReferenceDate)
            content(t)
        }
    }

    /// Leaf Wreath (Nature set) — a woven ring of overlapping leaves in three
    /// greens, dotted with tiny white blossoms and red berries, around a deep
    /// mossy hollow with a pale rim: the place the ball finishes.  Still.
    private var leafWreathGoal: some View {
        Canvas { ctx, size in
            let cx: CGFloat = size.width / 2, cy: CGFloat = size.height / 2
            let R: CGFloat = min(size.width, size.height) / 2 * 0.95
            let c = CGPoint(x: cx, y: cy)
            func disc(_ r: CGFloat) -> Path {
                Path(ellipseIn: CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2))
            }
            func polar(_ a: Double, _ r: CGFloat) -> CGPoint {
                CGPoint(x: cx + CGFloat(cos(a)) * r, y: cy + CGFloat(sin(a)) * r)
            }
            // Soft grass bed.
            ctx.fill(disc(R), with: .radialGradient(Gradient(colors: [
                Color(red: 0.36, green: 0.62, blue: 0.28), Color(red: 0.20, green: 0.44, blue: 0.18)]),
                center: c, startRadius: 0, endRadius: R))

            // A leaf: pointed oval from `from` toward `to`, with a midrib.
            func leaf(_ g: GraphicsContext, _ from: CGPoint, _ to: CGPoint, _ width: CGFloat, _ fill: Color, _ rib: Color) {
                let dx: CGFloat = to.x - from.x, dy: CGFloat = to.y - from.y
                let len: CGFloat = max(0.001, hypot(dx, dy))
                let nx: CGFloat = -dy / len * width, ny: CGFloat = dx / len * width
                let mid = CGPoint(x: (from.x + to.x) / 2, y: (from.y + to.y) / 2)
                var p = Path()
                p.move(to: from)
                p.addQuadCurve(to: to, control: CGPoint(x: mid.x + nx, y: mid.y + ny))
                p.addQuadCurve(to: from, control: CGPoint(x: mid.x - nx, y: mid.y - ny))
                g.fill(p, with: .color(fill))
                var m = Path()
                m.move(to: from); m.addLine(to: to)
                g.stroke(m, with: .color(rib), lineWidth: max(0.5, R * 0.018))
            }
            let greens: [Color] = [Color(red: 0.12, green: 0.40, blue: 0.16),
                                   Color(red: 0.24, green: 0.58, blue: 0.22),
                                   Color(red: 0.50, green: 0.80, blue: 0.36)]
            let rib = Color(red: 0.06, green: 0.24, blue: 0.10).opacity(0.70)
            // Three woven rows: outer dark, middle mid-green, inner bright,
            // every leaf laid at a slant the same way round, like a wreath.
            let rows: [(count: Int, r0: CGFloat, r1: CGFloat, slant: Double, w: CGFloat)] = [
                (16, 0.98, 0.72, 0.36, 0.085),
                (14, 0.86, 0.60, 0.42, 0.080),
                (12, 0.72, 0.48, 0.48, 0.070),
            ]
            for (ri, row) in rows.enumerated() {
                for k in 0..<row.count {
                    let a: Double = Double(k) / Double(row.count) * Double.pi * 2 + Double(ri) * 0.21
                    leaf(ctx, polar(a, R * row.r1), polar(a + row.slant, R * row.r0),
                         R * row.w, greens[ri], rib)
                }
            }
            // Tiny blossoms (white, yellow heart) and a few red berries tucked in.
            for k in 0..<6 {
                let a: Double = Double(k) / 6 * Double.pi * 2 + 0.30
                let p = polar(a, R * 0.76)
                let pr: CGFloat = R * 0.050
                for q in 0..<5 {
                    let pa: Double = Double(q) / 5 * Double.pi * 2
                    let pp = CGPoint(x: p.x + CGFloat(cos(pa)) * pr, y: p.y + CGFloat(sin(pa)) * pr)
                    ctx.fill(Path(ellipseIn: CGRect(x: pp.x - pr * 0.62, y: pp.y - pr * 0.62,
                                                    width: pr * 1.24, height: pr * 1.24)),
                             with: .color(Color.white.opacity(0.95)))
                }
                ctx.fill(Path(ellipseIn: CGRect(x: p.x - pr * 0.5, y: p.y - pr * 0.5, width: pr, height: pr)),
                         with: .color(Color(red: 1.0, green: 0.82, blue: 0.22)))
                let b = polar(a + 0.52, R * 0.64)
                let br: CGFloat = R * 0.034
                ctx.fill(Path(ellipseIn: CGRect(x: b.x - br, y: b.y - br, width: br * 2, height: br * 2)),
                         with: .color(Color(red: 0.80, green: 0.14, blue: 0.14)))
            }
            // The hollow: deep moss green, a pale rim, a bright heart.
            ctx.fill(disc(R * 0.40), with: .radialGradient(Gradient(colors: [
                Color(red: 0.03, green: 0.14, blue: 0.06), Color(red: 0.08, green: 0.28, blue: 0.12)]),
                center: c, startRadius: 0, endRadius: R * 0.40))
            ctx.stroke(disc(R * 0.40), with: .color(Color(red: 0.92, green: 0.97, blue: 0.84)), lineWidth: max(1, R * 0.05))
            ctx.fill(disc(R * 0.11), with: .color(Color(red: 0.92, green: 0.97, blue: 0.84).opacity(0.90)))
            ctx.stroke(disc(R), with: .color(Color.black.opacity(0.55)), lineWidth: 1.4)
        }
        .clipShape(Circle())
    }

    /// Tree Stump (Nature set) — a mossy tree stump seen from above.  The
    /// stump IS the target: an uneven ring of dark bark, pale heartwood
    /// carrying slightly wobbly growth rings (early wood and late wood), a
    /// couple of drying cracks running out from the middle, and a dark
    /// hollow heart with a pale rim where the ball finishes.  Moss creeps
    /// over the bark on one side and two small mushrooms sit at the edge.
    /// Wood browns, cream and Nature's greens only.  Still.
    private var treeStumpGoal: some View {
        Canvas { ctx, size in
            let cx: CGFloat = size.width / 2, cy: CGFloat = size.height / 2
            let R: CGFloat = min(size.width, size.height) / 2 * 0.95
            let c = CGPoint(x: cx, y: cy)
            func disc(_ r: CGFloat) -> Path {
                Path(ellipseIn: CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2))
            }
            /// A closed, slightly uneven ring: radius `r` wobbled by a few
            /// low harmonics, so no two rings are perfect circles.
            func wobbly(_ r: CGFloat, _ amp: CGFloat, _ seed: Double) -> Path {
                var p = Path()
                let steps: Int = 72
                for k in 0...steps {
                    let a: Double = Double(k) / Double(steps) * Double.pi * 2
                    let w1: Double = sin(a * 3 + seed) * 0.55
                    let w2: Double = sin(a * 5 + seed * 1.7) * 0.30
                    let w3: Double = sin(a * 9 + seed * 2.3) * 0.15
                    let rr: CGFloat = r + amp * CGFloat(w1 + w2 + w3)
                    let pt = CGPoint(x: cx + CGFloat(cos(a)) * rr, y: cy + CGFloat(sin(a)) * rr)
                    if k == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
                }
                p.closeSubpath()
                return p
            }
            let barkDark  = Color(red: 0.22, green: 0.14, blue: 0.08)
            let bark      = Color(red: 0.38, green: 0.26, blue: 0.15)
            let sapwood   = Color(red: 0.90, green: 0.79, blue: 0.58)
            let heartwood = Color(red: 0.78, green: 0.62, blue: 0.40)
            let ringLine  = Color(red: 0.50, green: 0.34, blue: 0.18)
            let cream     = Color(red: 0.96, green: 0.92, blue: 0.80)

            // Soft ground shadow so the stump sits on the floor.
            ctx.fill(disc(R), with: .color(Color.black.opacity(0.22)))

            // Bark: an uneven outline, darker outside, with short radial furrows.
            let barkOuter: Path = wobbly(R * 0.94, R * 0.045, 0.7)
            ctx.fill(barkOuter, with: .color(barkDark))
            ctx.fill(wobbly(R * 0.89, R * 0.035, 1.9), with: .color(bark))
            for k in 0..<26 {
                let a: Double = Double(k) / 26 * Double.pi * 2 + 0.11
                let r0: CGFloat = R * 0.80
                let r1: CGFloat = R * (0.90 + 0.03 * CGFloat(sin(Double(k) * 2.1)))
                var f = Path()
                f.move(to: CGPoint(x: cx + CGFloat(cos(a)) * r0, y: cy + CGFloat(sin(a)) * r0))
                f.addLine(to: CGPoint(x: cx + CGFloat(cos(a + 0.03)) * r1, y: cy + CGFloat(sin(a + 0.03)) * r1))
                ctx.stroke(f, with: .color(barkDark.opacity(0.55)), lineWidth: max(0.6, R * 0.022))
            }

            // The cut face: pale sapwood shading to warmer heartwood.
            let face: Path = wobbly(R * 0.78, R * 0.022, 3.1)
            ctx.fill(face, with: .radialGradient(Gradient(stops: [
                .init(color: heartwood, location: 0.0),
                .init(color: heartwood, location: 0.50),
                .init(color: sapwood, location: 0.78),
                .init(color: sapwood, location: 1.0)]),
                center: c, startRadius: 0, endRadius: R * 0.78))
            ctx.stroke(face, with: .color(barkDark.opacity(0.65)), lineWidth: max(0.8, R * 0.022))

            // Growth rings: the target.  Uneven spacing (wide and narrow
            // years), every third one bolder, all concentric on the heart.
            let ringRadii: [CGFloat] = [0.72, 0.66, 0.615, 0.56, 0.52, 0.47, 0.43, 0.385, 0.35]
            for (k, rr) in ringRadii.enumerated() {
                let bold: Bool = k % 3 == 0
                let ringOpacity: Double = bold ? 0.62 : 0.34
                let ringWidth: CGFloat = bold ? max(0.9, R * 0.026) : max(0.6, R * 0.014)
                ctx.stroke(wobbly(R * rr, R * 0.014, 4.0 + Double(k) * 0.9),
                           with: .color(ringLine.opacity(ringOpacity)), lineWidth: ringWidth)
            }

            // Two drying cracks, running from near the heart toward the bark.
            let cracks: [(a: Double, r0: CGFloat, r1: CGFloat, bend: Double)] = [
                (a: -0.62, r0: 0.31, r1: 0.74, bend: 0.07),
                (a: 2.35,  r0: 0.33, r1: 0.60, bend: -0.06),
            ]
            for cr in cracks {
                var p = Path()
                p.move(to: CGPoint(x: cx + CGFloat(cos(cr.a)) * R * cr.r0,
                                   y: cy + CGFloat(sin(cr.a)) * R * cr.r0))
                let mid: CGFloat = (cr.r0 + cr.r1) / 2
                p.addLine(to: CGPoint(x: cx + CGFloat(cos(cr.a + cr.bend)) * R * mid,
                                      y: cy + CGFloat(sin(cr.a + cr.bend)) * R * mid))
                let endA: Double = cr.a - cr.bend * 0.4
                p.addLine(to: CGPoint(x: cx + CGFloat(cos(endA)) * R * cr.r1,
                                      y: cy + CGFloat(sin(endA)) * R * cr.r1))
                ctx.stroke(p, with: .color(barkDark.opacity(0.70)),
                           style: StrokeStyle(lineWidth: max(0.7, R * 0.020), lineCap: .round, lineJoin: .round))
            }

            // Moss creeping over the bark and onto the face, lower left only.
            let mossDark  = Color(red: 0.16, green: 0.40, blue: 0.16)
            let mossMid   = Color(red: 0.30, green: 0.58, blue: 0.24)
            let mossLight = Color(red: 0.52, green: 0.78, blue: 0.36)
            var mrng = SeededRNG(seed: 0x57_0A55)
            for _ in 0..<22 {
                let a: Double = 2.05 + mrng.nextUnit() * 1.45          // lower-left arc
                let rr: CGFloat = R * CGFloat(0.70 + mrng.nextUnit() * 0.24)
                let pr: CGFloat = R * CGFloat(0.045 + mrng.nextUnit() * 0.050)
                let pick: Double = mrng.nextUnit()
                let col: Color = pick < 0.40 ? mossDark : (pick < 0.80 ? mossMid : mossLight)
                let p = CGPoint(x: cx + CGFloat(cos(a)) * rr, y: cy + CGFloat(sin(a)) * rr)
                ctx.fill(Path(ellipseIn: CGRect(x: p.x - pr, y: p.y - pr * 0.85, width: pr * 2, height: pr * 1.7)),
                         with: .color(col.opacity(0.92)))
            }

            // Two small mushrooms at the edge (upper right): a tan cap with
            // a lighter top and a soft shadow.
            let caps: [(a: Double, r: CGFloat, s: CGFloat)] = [
                (a: -0.95, r: 0.86, s: 0.105),
                (a: -0.62, r: 0.90, s: 0.075),
            ]
            for m in caps {
                let p = CGPoint(x: cx + CGFloat(cos(m.a)) * R * m.r, y: cy + CGFloat(sin(m.a)) * R * m.r)
                let s: CGFloat = R * m.s
                let capRect = CGRect(x: p.x - s, y: p.y - s, width: s * 2, height: s * 2)
                ctx.fill(Path(ellipseIn: capRect.offsetBy(dx: s * 0.18, dy: s * 0.22)),
                         with: .color(Color.black.opacity(0.28)))
                ctx.fill(Path(ellipseIn: capRect),
                         with: .radialGradient(Gradient(colors: [
                            cream, Color(red: 0.82, green: 0.62, blue: 0.38), Color(red: 0.56, green: 0.36, blue: 0.20)]),
                            center: CGPoint(x: p.x - s * 0.25, y: p.y - s * 0.30), startRadius: 0, endRadius: s * 1.1))
                ctx.stroke(Path(ellipseIn: capRect),
                           with: .color(barkDark.opacity(0.55)), lineWidth: max(0.5, s * 0.14))
            }

            // The heart: a dark hollow with a pale rim and a bright pith —
            // the place the ball finishes (28% of the radius).
            let heartR: CGFloat = R * 0.28
            ctx.fill(disc(heartR), with: .radialGradient(Gradient(colors: [
                Color(red: 0.07, green: 0.04, blue: 0.02), Color(red: 0.20, green: 0.12, blue: 0.07)]),
                center: c, startRadius: 0, endRadius: heartR))
            ctx.stroke(disc(heartR), with: .color(cream), lineWidth: max(1, R * 0.045))
            ctx.fill(disc(R * 0.075), with: .color(cream.opacity(0.92)))
        }
        .clipShape(Circle())
    }

    /// Flame Ring (Fire set) — a burning hoop.  A charred floor, a thick
    /// glowing hoop of embers, and real flames standing on the hoop all the
    /// way round: each one rises (screen-up), leans and breathes slowly.  In
    /// the middle a white-hot bed of coals is the target.  Unlike the Flame
    /// goal (radial tongues, dark center) this is a hoop you roll into.
    private var flameRingGoal: some View {
        elementGoalClock { t in
            Canvas { ctx, size in
                let cx: CGFloat = size.width / 2, cy: CGFloat = size.height / 2
                let R: CGFloat = min(size.width, size.height) / 2 * 0.95
                let c = CGPoint(x: cx, y: cy)
                func disc(_ r: CGFloat) -> Path {
                    Path(ellipseIn: CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2))
                }
                // Charred ground.
                ctx.fill(disc(R), with: .radialGradient(Gradient(colors: [
                    Color(red: 0.36, green: 0.07, blue: 0.03), Color(red: 0.10, green: 0.02, blue: 0.02)]),
                    center: c, startRadius: 0, endRadius: R))
                // White-hot coal bed: the target.
                let pulse: Double = 0.92 + 0.08 * sin(t * 1.05)
                ctx.fill(disc(R * 0.46), with: .radialGradient(Gradient(colors: [
                    Color.white, Color(red: 1.0, green: 0.90, blue: 0.52),
                    Color(red: 1.0, green: 0.52, blue: 0.12).opacity(pulse),
                    Color(red: 0.60, green: 0.10, blue: 0.03).opacity(0.0)]),
                    center: c, startRadius: 0, endRadius: R * 0.46))
                // The hoop itself: dark iron under glowing embers.
                let hoopR: CGFloat = R * 0.66
                ctx.stroke(disc(hoopR), with: .color(Color(red: 0.16, green: 0.03, blue: 0.02)), lineWidth: R * 0.20)
                ctx.stroke(disc(hoopR), with: .color(Color(red: 0.98, green: 0.34, blue: 0.06)), lineWidth: R * 0.12)
                ctx.stroke(disc(hoopR), with: .color(Color(red: 1.00, green: 0.80, blue: 0.30).opacity(0.85)),
                           lineWidth: R * 0.045)
                // Flames standing on the hoop, all rising the same way (up).
                let n: Int = 16
                for layer in 0..<2 {
                    for i in 0..<n {
                        let fi: Double = Double(i)
                        let a: Double = fi / Double(n) * Double.pi * 2 + (layer == 0 ? 0.0 : 0.19)
                        let bx: CGFloat = cx + CGFloat(cos(a)) * hoopR
                        let by: CGFloat = cy + CGFloat(sin(a)) * hoopR
                        // Each flame breathes on a 5-to-6-second period and
                        // changes height by about a fifth: lazy fire, no flicker.
                        let breathe: Double = 0.89 + 0.11 * sin(t * (1.05 + 0.18 * Double(layer)) + fi * 2.3)
                        let hh: CGFloat = R * CGFloat(layer == 0 ? 0.40 : 0.24) * CGFloat(breathe)
                        let ww: CGFloat = R * (layer == 0 ? 0.105 : 0.060)
                        let sway: CGFloat = R * 0.04 * CGFloat(sin(t * 0.8 + fi * 1.7))
                        var f = Path()
                        f.move(to: CGPoint(x: bx - ww, y: by + ww * 0.4))
                        f.addQuadCurve(to: CGPoint(x: bx + sway, y: by - hh),
                                       control: CGPoint(x: bx - ww * 1.1, y: by - hh * 0.45))
                        f.addQuadCurve(to: CGPoint(x: bx + ww, y: by + ww * 0.4),
                                       control: CGPoint(x: bx + ww * 1.1 + sway * 0.5, y: by - hh * 0.40))
                        f.closeSubpath()
                        let col: Color = layer == 0
                            ? Color(red: 1.00, green: 0.42, blue: 0.08).opacity(0.92)
                            : Color(red: 1.00, green: 0.88, blue: 0.42).opacity(0.95)
                        ctx.fill(f, with: .color(col))
                    }
                }
                ctx.stroke(disc(R), with: .color(Color.black.opacity(0.55)), lineWidth: 1.4)
            }
        }
        .clipShape(Circle())
    }

    /// Whirlpool (Water set) — water turning slowly into a deep center.  Five
    /// foam-edged spiral arms wind inward and rotate at a calm, steady pace
    /// (about one turn in 20 seconds); flecks of foam ride the current; the
    /// dark eye with its pale rim is the target.
    private var whirlpoolGoal: some View {
        elementGoalClock { t in
            Canvas { ctx, size in
                let cx: CGFloat = size.width / 2, cy: CGFloat = size.height / 2
                let R: CGFloat = min(size.width, size.height) / 2 * 0.95
                let c = CGPoint(x: cx, y: cy)
                func disc(_ r: CGFloat) -> Path {
                    Path(ellipseIn: CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2))
                }
                func polar(_ a: Double, _ r: CGFloat) -> CGPoint {
                    CGPoint(x: cx + CGFloat(cos(a)) * r, y: cy + CGFloat(sin(a)) * r)
                }
                // Water: bright at the rim, deepening toward the eye.
                ctx.fill(disc(R), with: .radialGradient(Gradient(colors: [
                    Color(red: 0.03, green: 0.10, blue: 0.32), Color(red: 0.10, green: 0.36, blue: 0.78),
                    Color(red: 0.34, green: 0.68, blue: 0.96), Color(red: 0.62, green: 0.88, blue: 1.00)]),
                    center: c, startRadius: R * 0.12, endRadius: R))
                let spin: Double = t * 0.24          // one turn in about 26 seconds
                let arms: Int = 5
                for k in 0..<arms {
                    let base: Double = Double(k) / Double(arms) * Double.pi * 2 + spin
                    var arm = Path()
                    var shade = Path()
                    let steps: Int = 18
                    for j in 0...steps {
                        let u: Double = Double(j) / Double(steps)
                        let rr: CGFloat = R * CGFloat(0.96 - 0.66 * u)
                        let ang: Double = base + u * 2.9
                        let p = polar(ang, rr)
                        let q = polar(ang + 0.16, rr)
                        if j == 0 { arm.move(to: p); shade.move(to: q) }
                        else { arm.addLine(to: p); shade.addLine(to: q) }
                    }
                    // Dark trough beside each foam line gives the water depth.
                    ctx.stroke(shade, with: .color(Color(red: 0.02, green: 0.12, blue: 0.40).opacity(0.38)),
                               style: StrokeStyle(lineWidth: max(1, R * 0.09), lineCap: .round, lineJoin: .round))
                    ctx.stroke(arm, with: .color(Color.white.opacity(0.80)),
                               style: StrokeStyle(lineWidth: max(1, R * 0.05), lineCap: .round, lineJoin: .round))
                }
                // Foam flecks carried round and drawn slowly inward.
                for i in 0..<9 {
                    let fi: Double = Double(i)
                    let prog: Double = (t * 0.04 + fi * 0.111).truncatingRemainder(dividingBy: 1.0)
                    let rr: CGFloat = R * CGFloat(0.92 - 0.56 * prog)
                    let ang: Double = fi * 2.4 + spin * 1.25 + prog * 2.4
                    let p = polar(ang, rr)
                    let fr: CGFloat = max(0.5, R * 0.030)
                    ctx.fill(Path(ellipseIn: CGRect(x: p.x - fr, y: p.y - fr, width: fr * 2, height: fr * 2)),
                             with: .color(Color.white.opacity(0.75 * sin(prog * Double.pi))))
                }
                // The eye.
                ctx.fill(disc(R * 0.30), with: .radialGradient(Gradient(colors: [
                    Color(red: 0.00, green: 0.02, blue: 0.10), Color(red: 0.04, green: 0.16, blue: 0.44)]),
                    center: c, startRadius: 0, endRadius: R * 0.30))
                ctx.stroke(disc(R * 0.30), with: .color(Color(red: 0.78, green: 0.93, blue: 1.0)), lineWidth: max(1, R * 0.045))
                ctx.stroke(disc(R), with: .color(Color.black.opacity(0.55)), lineWidth: 1.4)
            }
        }
        .clipShape(Circle())
    }

    /// Storm Eye (Storm set, id `thunderRing`) — a storm seen from above:
    /// spiral cloud bands turning very slowly around a calm, pale eye where
    /// the ball finishes.  Rarely a forked bolt crosses the cloud wall and
    /// lights it.  Frozen and flash-free under Reduce Motion; a frozen tile
    /// shows one bolt.
    private var stormEyeGoal: some View {
        TimelineView(.animation(minimumInterval: cosmeticMotion.frameInterval(1.0 / 20.0),
                                paused: reduceMotion || cosmeticMotion.isPaused(reduceMotion: reduceMotion))) { tl in
            Canvas { ctx, size in
                let t: Double = heroTime ?? (reduceMotion ? 0.0 : tl.date.timeIntervalSinceReferenceDate)
                let cx = size.width / 2, cy = size.height / 2
                let R: CGFloat = min(size.width, size.height) / 2 * 0.95
                let c = CGPoint(x: cx, y: cy)
                func disc(_ r: CGFloat) -> Path {
                    Path(ellipseIn: CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2))
                }
                func polar(_ a: Double, _ r: CGFloat) -> CGPoint {
                    CGPoint(x: cx + CGFloat(cos(a)) * r, y: cy + CGFloat(sin(a)) * r)
                }
                ctx.fill(disc(R), with: .radialGradient(Gradient(colors: [
                    Color(red: 0.30, green: 0.31, blue: 0.37), Color(red: 0.11, green: 0.12, blue: 0.16)]),
                    center: c, startRadius: R * 0.25, endRadius: R))
                // Spiral cloud bands; the whole storm turns once every ~70 s.
                let turn: Double = t * 0.09
                let bandWide = StrokeStyle(lineWidth: max(2, R * 0.20), lineCap: .round, lineJoin: .round)
                let bandThin = StrokeStyle(lineWidth: max(1, R * 0.07), lineCap: .round, lineJoin: .round)
                for k in 0..<4 {
                    let base: Double = turn + Double(k) / 4.0 * Double.pi * 2.0
                    var arm = Path()
                    let steps = 18
                    for j in 0...steps {
                        let u: Double = Double(j) / Double(steps)
                        let rr: CGFloat = R * CGFloat(0.92 - 0.52 * u)
                        let q = polar(base + u * 2.6, rr)
                        if j == 0 { arm.move(to: q) } else { arm.addLine(to: q) }
                    }
                    ctx.stroke(arm, with: .color(Color(red: 0.55, green: 0.57, blue: 0.63).opacity(0.42)), style: bandWide)
                    ctx.stroke(arm, with: .color(Color(red: 0.82, green: 0.84, blue: 0.90).opacity(0.50)), style: bandThin)
                }
                // Rare lightning across the cloud wall.
                let strike = StormArt.strike(t, seed: 0.45, frozen: heroTime != nil, still: reduceMotion)
                if strike.level > 0.02 {
                    var rng = SeededRNG(seed: strike.id &* 7919 &+ 41)
                    let a0: Double = rng.nextUnit() * Double.pi * 2.0
                    let a1: Double = a0 + 0.5 + rng.nextUnit() * 0.6
                    ctx.fill(disc(R), with: .radialGradient(
                        Gradient(colors: [StormArt.glow.opacity(0.40 * strike.level), .clear]),
                        center: polar(a0 + 0.3, R * 0.65), startRadius: 0, endRadius: R * 0.8))
                    StormArt.drawBolt(ctx, from: polar(a0, R * 0.90), to: polar(a1, R * 0.46),
                                      seed: strike.id, level: strike.level, width: max(0.8, R * 0.05))
                }
                // The calm eye: a clear, pale center with a defined edge.
                ctx.fill(disc(R * 0.34), with: .radialGradient(Gradient(colors: [
                    Color(red: 0.93, green: 0.95, blue: 0.98), Color(red: 0.66, green: 0.70, blue: 0.78)]),
                    center: c, startRadius: 0, endRadius: R * 0.34))
                ctx.stroke(disc(R * 0.34), with: .color(Color(red: 0.08, green: 0.08, blue: 0.11).opacity(0.80)),
                           lineWidth: max(1, R * 0.045))
                ctx.stroke(disc(R), with: .color(Color.black.opacity(0.55)), lineWidth: 1.4)
            }
        }
        .clipShape(Circle())
    }

    /// Scribble (Sketchbook) — a target someone drew on the page in pencil:
    /// two wobbly rings gone over twice, light hatching between them, and a
    /// scribbled-in bullseye with a ring around it.  A faint paper disc sits
    /// under it so it also reads on dark floors; on the Paper floor it looks
    /// drawn straight onto the page.  No motion.
    private var scribbleGoal: some View {
        Canvas { ctx, size in
            let cx = size.width / 2, cy = size.height / 2
            let R: CGFloat = min(size.width, size.height) / 2 * 0.95
            let graphite = Color(red: 0.16, green: 0.16, blue: 0.19)
            func wobblyRing(_ radius: CGFloat, _ phase: Double, _ wobble: CGFloat) -> Path {
                var p = Path()
                let steps = 48
                // Overshoot a little past a full turn, like a hand closing a circle.
                for j in 0...(steps + 4) {
                    let a: Double = Double(j) / Double(steps) * Double.pi * 2.0 + phase
                    let rr: CGFloat = radius
                        + CGFloat(sin(a * 3.0 + phase * 2.0)) * wobble
                        + CGFloat(sin(a * 7.0 + phase)) * wobble * 0.4
                        + CGFloat(j) / CGFloat(steps) * wobble * 0.8
                    let q = CGPoint(x: cx + CGFloat(cos(a)) * rr, y: cy + CGFloat(sin(a)) * rr)
                    if j == 0 { p.move(to: q) } else { p.addLine(to: q) }
                }
                return p
            }
            let page = Path(ellipseIn: CGRect(x: cx - R, y: cy - R, width: R * 2, height: R * 2))
            ctx.fill(page, with: .color(Color(red: 0.98, green: 0.98, blue: 0.96).opacity(0.90)))
            // Light hatching in the outer band.
            ctx.drawLayer { l in
                l.clip(to: page)
                var hatch = Path()
                let gap: CGFloat = max(2.2, R * 0.13)
                var x: CGFloat = -R * 2
                while x < R * 2 {
                    hatch.move(to: CGPoint(x: cx + x, y: cy - R))
                    hatch.addLine(to: CGPoint(x: cx + x + R * 0.9, y: cy + R))
                    x += gap
                }
                l.stroke(hatch, with: .color(graphite.opacity(0.13)), lineWidth: max(0.5, R * 0.025))
            }
            // Clear the inner field again so the rings read.
            let inner = Path(ellipseIn: CGRect(x: cx - R * 0.60, y: cy - R * 0.60, width: R * 1.2, height: R * 1.2))
            ctx.fill(inner, with: .color(Color(red: 0.98, green: 0.98, blue: 0.96)))
            let line = StrokeStyle(lineWidth: max(0.8, R * 0.045), lineCap: .round, lineJoin: .round)
            ctx.stroke(wobblyRing(R * 0.88, 0.4, R * 0.022), with: .color(graphite.opacity(0.80)), style: line)
            ctx.stroke(wobblyRing(R * 0.84, 2.1, R * 0.030), with: .color(graphite.opacity(0.45)), style: line)
            ctx.stroke(wobblyRing(R * 0.60, 1.3, R * 0.022), with: .color(graphite.opacity(0.75)), style: line)
            ctx.stroke(wobblyRing(R * 0.57, 3.4, R * 0.028), with: .color(graphite.opacity(0.40)), style: line)
            // Bullseye: scribbled solid, then ringed.
            var fillScribble = Path()
            let br: CGFloat = R * 0.27
            for j in 0...44 {
                let a: Double = Double(j) * 0.55
                let rr: CGFloat = br * CGFloat(j) / 44
                let q = CGPoint(x: cx + CGFloat(cos(a)) * rr, y: cy + CGFloat(sin(a)) * rr)
                if j == 0 { fillScribble.move(to: q) } else { fillScribble.addLine(to: q) }
            }
            ctx.fill(Path(ellipseIn: CGRect(x: cx - br, y: cy - br, width: br * 2, height: br * 2)),
                     with: .color(graphite.opacity(0.55)))
            ctx.stroke(fillScribble, with: .color(graphite.opacity(0.85)),
                       style: StrokeStyle(lineWidth: max(1, R * 0.07), lineCap: .round, lineJoin: .round))
            ctx.stroke(wobblyRing(br * 1.12, 0.9, R * 0.018), with: .color(graphite.opacity(0.90)), style: line)
        }
        .clipShape(Circle())
    }

    /// Reusable static banded-target renderer for the Standard goals — the same
    /// recipe as `simpleBullseyeTarget`, driven by a caller-supplied colour ramp
    /// (OUTER → INNER, from the goal's `targetBands`).  No particles; a faint
    /// breathe keeps it alive.
    private func bandedTargetGoal(_ colors: [Color]) -> some View {
        let ramp = colors.isEmpty ? [Color.gray] : colors
        return TimelineView(.animation(minimumInterval: cosmeticMotion.frameInterval(nil), paused: cosmeticMotion.isPaused(reduceMotion: reduceMotion))) { timeline in
            Canvas { ctx, size in
                let t: Double       = heroTime ?? (reduceMotion ? 0 : timeline.date.timeIntervalSinceReferenceDate)
                let breathe = 1.0 + sin(t * 1.3) * 0.025
                let cx = size.width / 2, cy = size.height / 2
                let maxR = min(size.width, size.height) / 2 * 0.95 * breathe
                let n = ramp.count
                let step = n > 1 ? 0.70 / Double(n - 1) : 0    // 1.0 … 0.30 spread

                for (i, color) in ramp.enumerated() {
                    let r = maxR * CGFloat(1.0 - Double(i) * step)
                    ctx.fill(Path(ellipseIn: CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2)),
                             with: .color(color))
                }
                // Outer dark rim — defines the shape against any background.
                ctx.stroke(Path(ellipseIn: CGRect(x: cx - maxR, y: cy - maxR, width: maxR * 2, height: maxR * 2)),
                           with: .color(Color.black.opacity(0.55)), lineWidth: 1.4)
                // Band dividers.
                for i in 1..<max(1, n) {
                    let r = maxR * CGFloat(1.0 - Double(i) * step)
                    ctx.stroke(Path(ellipseIn: CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2)),
                               with: .color(Color.black.opacity(0.30)), lineWidth: 0.7)
                }
                // Soft top-left highlight — subtle depth.
                ctx.fill(Path(ellipseIn: CGRect(x: cx - maxR, y: cy - maxR, width: maxR * 2, height: maxR * 2)),
                         with: .radialGradient(Gradient(colors: [Color.white.opacity(0.18), .clear]),
                                               center: CGPoint(x: cx - maxR * 0.30, y: cy - maxR * 0.30),
                                               startRadius: 0, endRadius: maxR * 0.95))
            }
        }
    }

    /// Aurora goal — a glowing northern-lights PORTAL: a deep-night disc with
    /// soft aurora light-clouds drifting and hue-shifting inside it, a breathing
    /// outer halo, a luminous teal-cyan rim with a bright glint that orbits it,
    /// and a bright inner core.  The signature animated centerpiece of the
    /// Aurora bundle.  Freezes gracefully under Reduce Motion.
    private var auroraGoal: some View {
        TimelineView(.animation(minimumInterval: cosmeticMotion.frameInterval(nil), paused: cosmeticMotion.isPaused(reduceMotion: reduceMotion))) { timeline in
            let t: Double = heroTime ?? (reduceMotion ? 0 : timeline.date.timeIntervalSinceReferenceDate)
            Canvas { ctx, size in
                let w = size.width, h = size.height
                let cx = w / 2, cy = h / 2
                let R  = min(w, h) / 2
                let center = CGPoint(x: cx, y: cy)
                let teal   = Color(red: 0.32, green: 0.96, blue: 0.80)

                // ── 1. Breathing outer halo ────────────────────────────────
                let pulse = 0.5 + 0.5 * sin(t * 1.6)
                ctx.fill(Path(ellipseIn: CGRect(x: cx - R, y: cy - R, width: R * 2, height: R * 2)),
                    with: .radialGradient(Gradient(stops: [
                        .init(color: teal.opacity(0.0),                 location: 0.46),
                        .init(color: teal.opacity(0.16 + 0.14 * pulse), location: 0.78),
                        .init(color: .clear,                            location: 1.0),
                    ]), center: center, startRadius: 0, endRadius: R))

                // ── 2. Portal disc (deep night) ────────────────────────────
                let pr = R * 0.74
                let disc = Path(ellipseIn: CGRect(x: cx - pr, y: cy - pr, width: pr * 2, height: pr * 2))
                ctx.fill(disc, with: .radialGradient(Gradient(stops: [
                    .init(color: Color(red: 0.06, green: 0.11, blue: 0.20), location: 0.0),
                    .init(color: Color(red: 0.03, green: 0.06, blue: 0.13), location: 0.7),
                    .init(color: Color(red: 0.01, green: 0.02, blue: 0.06), location: 1.0),
                ]), center: center, startRadius: 0, endRadius: pr))

                // ── 3. Aurora light-clouds drifting inside the portal ──────
                ctx.drawLayer { lc in
                    lc.clip(to: disc)
                    lc.blendMode = .plusLighter
                    let clouds: [(Double, Double, Double)] = [   // baseHue, phase, speed
                        (0.42, 0.0, 0.55), (0.54, 2.1, 0.40),
                        (0.74, 4.0, 0.46), (0.48, 5.4, 0.33),
                    ]
                    for (hue0, ph, spd) in clouds {
                        let hue = (hue0 + t * 0.04).truncatingRemainder(dividingBy: 1.0)
                        let col = Color(hue: hue, saturation: 0.74, brightness: 1.0)
                        let bx  = cx + CGFloat(cos(t * spd + ph)) * pr * 0.42
                        let by  = cy + CGFloat(sin(t * spd * 1.3 + ph)) * pr * 0.42
                        let br  = pr * 0.85
                        lc.fill(Path(ellipseIn: CGRect(x: bx - br, y: by - br, width: br * 2, height: br * 2)),
                                with: .radialGradient(Gradient(colors: [col.opacity(0.42), .clear]),
                                    center: CGPoint(x: bx, y: by), startRadius: 0, endRadius: br))
                    }
                }

                // ── 4. Bright inner core ───────────────────────────────────
                let cr = pr * 0.42
                ctx.fill(Path(ellipseIn: CGRect(x: cx - cr, y: cy - cr, width: cr * 2, height: cr * 2)),
                    with: .radialGradient(Gradient(colors: [
                        Color.white.opacity(0.85), teal.opacity(0.5), .clear]),
                        center: center, startRadius: 0, endRadius: cr))

                // ── 5. Luminous rim + an orbiting glint ────────────────────
                ctx.stroke(disc, with: .color(teal.opacity(0.9)), lineWidth: max(1.4, R * 0.045))
                let ga = t * 0.9
                let gx = cx + CGFloat(cos(ga)) * pr
                let gy = cy + CGFloat(sin(ga)) * pr
                let gs = R * 0.18
                ctx.fill(Path(ellipseIn: CGRect(x: gx - gs, y: gy - gs, width: gs * 2, height: gs * 2)),
                    with: .radialGradient(Gradient(colors: [Color.white.opacity(0.9), teal.opacity(0.4), .clear]),
                        center: CGPoint(x: gx, y: gy), startRadius: 0, endRadius: gs))
            }
        }
    }

    /// Reusable static ring-portal renderer for the portal-style Standard goals
    /// — concentric glowing rings (OUTER dark → INNER bright, from the goal's
    /// `portalStops`) reading as a tunnel.  Static: no particles, just a faint
    /// breathe + a soft core glow.
    private func ringPortalGoal(_ colors: [Color]) -> some View {
        let ramp  = colors.isEmpty ? [Color.black, Color.white] : colors
        let inner = Array(ramp.reversed())             // bright centre first
        return TimelineView(.animation(minimumInterval: cosmeticMotion.frameInterval(nil), paused: cosmeticMotion.isPaused(reduceMotion: reduceMotion))) { timeline in
            Canvas { ctx, size in
                let t: Double       = heroTime ?? (reduceMotion ? 0 : timeline.date.timeIntervalSinceReferenceDate)
                let breathe = 1.0 + sin(t * 1.3) * 0.03
                let cx = size.width / 2, cy = size.height / 2
                let maxR = min(size.width, size.height) / 2 * 0.95 * breathe

                // Base radial fill: bright centre → dark edge.
                ctx.fill(Path(ellipseIn: CGRect(x: cx - maxR, y: cy - maxR, width: maxR * 2, height: maxR * 2)),
                         with: .radialGradient(Gradient(colors: inner),
                                               center: CGPoint(x: cx, y: cy),
                                               startRadius: 0, endRadius: maxR))
                // Concentric ring strokes for tunnel depth (additive glow).
                var g = ctx; g.blendMode = .plusLighter
                let rings = max(3, inner.count + 1)
                for i in 0..<rings {
                    let r = maxR * CGFloat(0.92 - Double(i) * (0.74 / Double(rings)))
                    let c = inner[min(inner.count - 1, i)]
                    g.stroke(Path(ellipseIn: CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2)),
                             with: .color(c.opacity(0.5)), lineWidth: max(1.0, maxR * 0.05))
                }
                // Bright core glow.
                let cr = maxR * 0.26
                g.fill(Path(ellipseIn: CGRect(x: cx - cr, y: cy - cr, width: cr * 2, height: cr * 2)),
                       with: .radialGradient(Gradient(colors: [Color.white.opacity(0.95), .clear]),
                                             center: CGPoint(x: cx, y: cy), startRadius: 0, endRadius: cr))
                // Outer dark rim.
                ctx.stroke(Path(ellipseIn: CGRect(x: cx - maxR, y: cy - maxR, width: maxR * 2, height: maxR * 2)),
                           with: .color(Color.black.opacity(0.55)), lineWidth: 1.4)
            }
        }
        .clipShape(Circle())
    }

    /// Hole-in-One goal (Golf bundle) — a golf-green disc with a
    /// dark hole in the middle and a red flag on a white pole rising
    /// out of it.  Static (no animation) so it reads at a glance.
    private var holeInOneGoal: some View {
        Canvas { ctx, size in
            let w  = size.width
            let h  = size.height
            let cx = w / 2
            let cy = h / 2
            let r  = min(w, h) / 2 * 0.95

            // Green disc — golf-course turf colour with a subtle
            // radial gradient so it doesn't look flat.
            ctx.fill(
                Path(ellipseIn: CGRect(x: cx - r, y: cy - r,
                                       width: r * 2, height: r * 2)),
                with: .radialGradient(
                    Gradient(colors: [
                        Color(red: 0.55, green: 0.78, blue: 0.30),
                        Color(red: 0.35, green: 0.60, blue: 0.22),
                    ]),
                    center: CGPoint(x: cx - r * 0.3, y: cy - r * 0.3),
                    startRadius: 0,
                    endRadius:   r
                )
            )
            // Mowing stripes across the putting surface (clipped to the green).
            var mown = ctx
            mown.clip(to: Path(ellipseIn: CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2)))
            let band: CGFloat = r * 0.30
            var bx: CGFloat = cx - r * 1.6
            var odd = false
            while bx < cx + r * 1.6 {
                if odd {
                    var stripe = Path()
                    stripe.move(to: CGPoint(x: bx, y: cy - r))
                    stripe.addLine(to: CGPoint(x: bx + band, y: cy - r))
                    stripe.addLine(to: CGPoint(x: bx + band + r * 0.5, y: cy + r))
                    stripe.addLine(to: CGPoint(x: bx + r * 0.5, y: cy + r))
                    stripe.closeSubpath()
                    mown.fill(stripe, with: .color(Color.white.opacity(0.09)))
                }
                odd.toggle()
                bx += band
            }
            // The collar: a ring of longer, darker grass round the green.
            ctx.stroke(
                Path(ellipseIn: CGRect(x: cx - r * 0.94, y: cy - r * 0.94,
                                       width: r * 1.88, height: r * 1.88)),
                with: .color(Color(red: 0.16, green: 0.36, blue: 0.10).opacity(0.80)),
                lineWidth: r * 0.12
            )
            ctx.stroke(
                Path(ellipseIn: CGRect(x: cx - r, y: cy - r,
                                       width: r * 2, height: r * 2)),
                with: .color(Color(red: 0.10, green: 0.24, blue: 0.06).opacity(0.85)),
                lineWidth: 1.2
            )

            // The cup — a dark hole, ~30% of the green's radius, with the
            // white liner showing on its far wall and a lit near lip.
            let holeR = r * 0.30
            let holeRect = CGRect(x: cx - holeR, y: cy - holeR, width: holeR * 2, height: holeR * 2)
            ctx.fill(
                Path(ellipseIn: holeRect),
                with: .radialGradient(
                    Gradient(colors: [Color(red: 0.02, green: 0.03, blue: 0.02),
                                      Color(red: 0.07, green: 0.09, blue: 0.06)]),
                    center: CGPoint(x: cx + holeR * 0.2, y: cy + holeR * 0.3),
                    startRadius: 0, endRadius: holeR * 1.2)
            )
            var liner = Path()
            liner.addArc(center: CGPoint(x: cx, y: cy), radius: holeR * 0.86,
                         startAngle: .degrees(200), endAngle: .degrees(340), clockwise: false)
            ctx.stroke(liner, with: .color(Color.white.opacity(0.55)),
                       style: StrokeStyle(lineWidth: max(1, holeR * 0.16), lineCap: .round))
            ctx.stroke(Path(ellipseIn: holeRect),
                       with: .color(Color(red: 0.74, green: 0.90, blue: 0.48).opacity(0.80)),
                       lineWidth: max(0.8, r * 0.035))
            // The flagstick's shadow lying across the green.
            var shade = Path()
            shade.move(to: CGPoint(x: cx + r * 0.05, y: cy))
            shade.addLine(to: CGPoint(x: cx + r * 0.72, y: cy + r * 0.34))
            ctx.stroke(shade, with: .color(Color.black.opacity(0.16)),
                       style: StrokeStyle(lineWidth: max(1.2, r * 0.045), lineCap: .round))

            // Flagstick — thin white pole rising up from the hole's
            // centre, offset slightly so the flag overhangs the green.
            let poleTop = cy - r * 1.05
            let poleX   = cx + r * 0.05
            var pole = Path()
            pole.move(to: CGPoint(x: poleX, y: cy))
            pole.addLine(to: CGPoint(x: poleX, y: poleTop))
            ctx.stroke(pole,
                       with: .color(Color(white: 0.95)),
                       lineWidth: max(1.5, r * 0.05))

            // Red triangular flag at the top of the pole.
            var flag = Path()
            flag.move(to: CGPoint(x: poleX, y: poleTop))
            flag.addLine(to: CGPoint(x: poleX + r * 0.55, y: poleTop + r * 0.14))
            flag.addLine(to: CGPoint(x: poleX, y: poleTop + r * 0.30))
            flag.closeSubpath()
            ctx.fill(flag, with: .color(Color(red: 0.90, green: 0.18, blue: 0.18)))
            ctx.stroke(flag,
                       with: .color(Color(red: 0.55, green: 0.08, blue: 0.05)),
                       lineWidth: 0.8)
        }
    }

    /// Tractor Beam goal (Space Travel bundle) — a small saucer at the
    /// top emitting a widening green light cone, with pulses of light
    /// descending the beam toward a glowing landing pad at the centre
    /// (the actual win zone).  Animated via TimelineView; Reduce Motion
    /// freezes the descending pulses but keeps the beam + pad.
    private var tractorBeamGoal: some View {
        TimelineView(.animation(minimumInterval: cosmeticMotion.frameInterval(nil), paused: cosmeticMotion.isPaused(reduceMotion: reduceMotion))) { timeline in
            Canvas { ctx, size in
                let t: Double  = heroTime ?? (reduceMotion ? 0 : timeline.date.timeIntervalSinceReferenceDate)
                let w  = size.width
                let h  = size.height
                let cx = w / 2

                // Landing pad — bright green disc at the centre (the
                // win zone the ball rolls into).
                let padCy = h * 0.58
                let padR  = min(w, h) * 0.26
                ctx.fill(
                    Path(ellipseIn: CGRect(x: cx - padR, y: padCy - padR * 0.55,
                                           width: padR * 2, height: padR * 1.1)),
                    with: .radialGradient(
                        Gradient(colors: [
                            Color(red: 0.65, green: 1.00, blue: 0.78).opacity(0.95),
                            Color(red: 0.15, green: 0.85, blue: 0.50).opacity(0.55),
                            .clear,
                        ]),
                        center: CGPoint(x: cx, y: padCy),
                        startRadius: 0, endRadius: padR
                    )
                )

                // Beam cone — narrow at the saucer (top), wide at the
                // pad.  Soft green, semi-transparent.
                let saucerCy = h * 0.14
                let topHalf  = w * 0.10
                let botHalf  = padR * 0.95
                var beam = Path()
                beam.move(to: CGPoint(x: cx - topHalf, y: saucerCy))
                beam.addLine(to: CGPoint(x: cx + topHalf, y: saucerCy))
                beam.addLine(to: CGPoint(x: cx + botHalf, y: padCy))
                beam.addLine(to: CGPoint(x: cx - botHalf, y: padCy))
                beam.closeSubpath()
                ctx.fill(
                    beam,
                    with: .linearGradient(
                        Gradient(colors: [
                            Color(red: 0.40, green: 1.00, blue: 0.65).opacity(0.55),
                            Color(red: 0.20, green: 0.90, blue: 0.55).opacity(0.18),
                        ]),
                        startPoint: CGPoint(x: cx, y: saucerCy),
                        endPoint:   CGPoint(x: cx, y: padCy)
                    )
                )

                // Descending pulse bands — thin bright ellipses sliding
                // down the cone, looping.  Width interpolates with the
                // cone so they hug its edges.
                let pulseCount = 3
                for i in 0..<pulseCount {
                    let phase = (t * 0.7 + Double(i) / Double(pulseCount))
                        .truncatingRemainder(dividingBy: 1.0)
                    let py = saucerCy + (padCy - saucerCy) * CGFloat(phase)
                    let halfW = topHalf + (botHalf - topHalf) * CGFloat(phase)
                    let alpha = 0.55 * (1.0 - phase)
                    ctx.fill(
                        Path(ellipseIn: CGRect(x: cx - halfW, y: py - 2,
                                               width: halfW * 2, height: 4)),
                        with: .color(Color(red: 0.75, green: 1.00, blue: 0.80).opacity(alpha))
                    )
                }

                // Saucer at the top of the beam — small metallic disc
                // with a green dome.
                let saucerW = w * 0.42
                let saucerH = h * 0.16
                ctx.fill(
                    Path(ellipseIn: CGRect(x: cx - saucerW / 2, y: saucerCy - saucerH * 0.35,
                                           width: saucerW, height: saucerH)),
                    with: .linearGradient(
                        Gradient(colors: [
                            Color(red: 0.82, green: 0.88, blue: 0.94),
                            Color(red: 0.30, green: 0.36, blue: 0.44),
                        ]),
                        startPoint: CGPoint(x: cx, y: saucerCy - saucerH * 0.35),
                        endPoint:   CGPoint(x: cx, y: saucerCy + saucerH * 0.65)
                    )
                )
                let domeW = saucerW * 0.42
                let domeH = saucerH * 0.95
                ctx.fill(
                    Path(ellipseIn: CGRect(x: cx - domeW / 2, y: saucerCy - saucerH * 0.35 - domeH * 0.6,
                                           width: domeW, height: domeH)),
                    with: .color(Color(red: 0.30, green: 0.92, blue: 0.55).opacity(0.95))
                )
            }
        }
    }

    /// Inferno goal (Lava Flow) — a volcano's throat seen from above: a ring
    /// of molten lava around a dark vent, with slabs of cooled crust riding
    /// slowly round on the melt, a bright lip at the vent's edge and low
    /// flames licking lazily off the rim.  Slow and calm; Reduce Motion
    /// holds everything still.
    private var infernoGoal: some View {
        TimelineView(.animation(minimumInterval: cosmeticMotion.frameInterval(1.0 / 20.0), paused: cosmeticMotion.isPaused(reduceMotion: reduceMotion))) { timeline in
            Canvas { ctx, size in
                let t: Double  = heroTime ?? (reduceMotion ? 0 : timeline.date.timeIntervalSinceReferenceDate)
                let w: CGFloat = size.width
                let h: CGFloat = size.height
                let cx: CGFloat = w / 2
                let cy: CGFloat = h / 2
                let r: CGFloat = min(w, h) / 2 * 0.95
                let center = CGPoint(x: cx, y: cy)

                // Molten ring — dark vent bleeding out to a bright rim.
                ctx.fill(
                    Path(ellipseIn: CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2)),
                    with: .radialGradient(Gradient(stops: [
                        .init(color: Color(red: 0.03, green: 0.00, blue: 0.00), location: 0.00),
                        .init(color: Color(red: 0.07, green: 0.01, blue: 0.00), location: 0.38),
                        .init(color: Color(red: 0.90, green: 0.22, blue: 0.03), location: 0.52),
                        .init(color: Color(red: 1.00, green: 0.52, blue: 0.10), location: 0.74),
                        .init(color: Color(red: 1.00, green: 0.78, blue: 0.26), location: 0.92),
                        .init(color: Color(red: 1.00, green: 0.45, blue: 0.08).opacity(0.0), location: 1.00),
                    ]),
                    center: center, startRadius: 0, endRadius: r))

                // Slabs of cooled crust drifting round on the melt, in two
                // lanes turning opposite ways.
                let crust = Color(red: 0.13, green: 0.04, blue: 0.025)
                let crustEdge = Color(red: 0.42, green: 0.12, blue: 0.05)
                for lane in 0..<2 {
                    let laneR: CGFloat = r * (lane == 0 ? 0.64 : 0.80)
                    let slabs: Int = lane == 0 ? 5 : 7
                    let turn: Double = t * (lane == 0 ? 0.10 : -0.07)
                    let thick: CGFloat = r * (lane == 0 ? 0.11 : 0.09)
                    for k in 0..<slabs {
                        let a0: Double = turn + Double(k) / Double(slabs) * 2 * Double.pi
                        let spanFrac: Double = 0.50 + 0.25 * sin(Double(k) * 2.3 + Double(lane))
                        let span: Double = 2 * Double.pi / Double(slabs) * spanFrac
                        var slab = Path()
                        slab.addArc(center: center, radius: laneR,
                                    startAngle: .radians(a0), endAngle: .radians(a0 + span), clockwise: false)
                        ctx.stroke(slab, with: .color(crustEdge.opacity(0.85)),
                                   style: StrokeStyle(lineWidth: thick + 1.2, lineCap: .round))
                        ctx.stroke(slab, with: .color(crust.opacity(0.92)),
                                   style: StrokeStyle(lineWidth: thick, lineCap: .round))
                    }
                }

                // Low flames around the rim — additive so they glow.
                var fctx = ctx
                fctx.blendMode = .plusLighter
                let flames: Int = 14
                for i in 0..<flames {
                    let a: Double = Double(i) / Double(flames) * 2 * Double.pi
                    // A slow lick, not a flicker: ~5 s, changing by about 20%.
                    let flick: Double = 0.80 + 0.20 * sin(t * 1.25 + Double(i) * 1.7)
                    let baseR: CGFloat = r * 0.86
                    let tipR: CGFloat = r * CGFloat(0.94 + 0.10 * flick)
                    let perp: Double = a + Double.pi / 2
                    let wdt: CGFloat = r * 0.09
                    let bx: CGFloat = cx + CGFloat(cos(a)) * baseR
                    let by: CGFloat = cy + CGFloat(sin(a)) * baseR
                    let tx: CGFloat = cx + CGFloat(cos(a)) * tipR
                    let ty: CGFloat = cy + CGFloat(sin(a)) * tipR
                    let px: CGFloat = CGFloat(cos(perp)) * wdt
                    let py: CGFloat = CGFloat(sin(perp)) * wdt
                    var fl = Path()
                    fl.move(to: CGPoint(x: bx + px, y: by + py))
                    fl.addQuadCurve(to: CGPoint(x: tx, y: ty),
                                    control: CGPoint(x: bx + px * 0.5, y: by + py * 0.5))
                    fl.addQuadCurve(to: CGPoint(x: bx - px, y: by - py),
                                    control: CGPoint(x: bx - px * 0.5, y: by - py * 0.5))
                    fl.closeSubpath()
                    fctx.fill(fl, with: .color(Color(red: 1.0, green: 0.5, blue: 0.12).opacity(0.45 * flick)))
                }

                // The vent: a dark throat with a bright, slowly breathing lip
                // and a dull red glow far down.
                let ventR: CGFloat = r * 0.40
                let breath: Double = 0.84 + 0.16 * sin(t * 0.9)
                ctx.fill(Path(ellipseIn: CGRect(x: cx - ventR, y: cy - ventR, width: ventR * 2, height: ventR * 2)),
                         with: .radialGradient(Gradient(stops: [
                            .init(color: Color(red: 0.42, green: 0.05, blue: 0.01).opacity(0.55 * breath), location: 0.00),
                            .init(color: Color(red: 0.05, green: 0.00, blue: 0.00), location: 0.55),
                            .init(color: Color(red: 0.02, green: 0.00, blue: 0.00), location: 1.00),
                         ]), center: center, startRadius: 0, endRadius: ventR))
                let lip = Path(ellipseIn: CGRect(x: cx - ventR, y: cy - ventR, width: ventR * 2, height: ventR * 2))
                fctx.stroke(lip, with: .color(Color(red: 1.0, green: 0.42, blue: 0.08).opacity(0.50 * breath)),
                            lineWidth: max(1.5, r * 0.07))
                ctx.stroke(lip, with: .color(Color(red: 1.0, green: 0.86, blue: 0.45).opacity(0.90 * breath)),
                           lineWidth: max(0.6, r * 0.022))
            }
        }
    }

    /// Pentagram goal (Haunted) — a five-pointed star burned into charred
    /// stone, with a small ritual flame at each of its five points.  Its lines
    /// glow like embers, a brighter flare travels slowly along them (about
    /// 22 s for the whole star), and the flames lick lazily.
    /// The dark circle at the heart of the star is the target.  Reduce Motion
    /// holds it still.
    private var pentagramGoal: some View {
        TimelineView(.animation(minimumInterval: cosmeticMotion.frameInterval(1.0 / 20.0), paused: cosmeticMotion.isPaused(reduceMotion: reduceMotion))) { timeline in
            Canvas { ctx, size in
                let t: Double  = heroTime ?? (reduceMotion ? 0 : timeline.date.timeIntervalSinceReferenceDate)
                let w: CGFloat = size.width
                let h: CGFloat = size.height
                let cx: CGFloat = w / 2
                let cy: CGFloat = h / 2
                let r: CGFloat = min(w, h) / 2 * 0.95
                let center = CGPoint(x: cx, y: cy)

                // Charred stone.
                ctx.fill(
                    Path(ellipseIn: CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2)),
                    with: .radialGradient(Gradient(stops: [
                        .init(color: Color(red: 0.02, green: 0.01, blue: 0.01), location: 0.00),
                        .init(color: Color(red: 0.10, green: 0.04, blue: 0.035), location: 0.60),
                        .init(color: Color(red: 0.20, green: 0.07, blue: 0.05), location: 0.86),
                        .init(color: Color(red: 0.55, green: 0.12, blue: 0.03).opacity(0.0), location: 1.00),
                    ]),
                    center: center, startRadius: 0, endRadius: r))

                // Five ritual flames, one at each point of the star (not a
                // full ring of fire: that is the Inferno and Flame Ring
                // goals' look — quality standard R8, no two pieces alike).
                var fctx = ctx
                fctx.blendMode = .plusLighter
                let flames: Int = 5
                for i in 0..<flames {
                    let a: Double = Double.pi / 2 + Double(i) * 2 * Double.pi / 5
                    // A slow lick, not a flicker: ~5.5 s, changing by about 20%.
                    let flick: Double = 0.80 + 0.20 * sin(t * 1.15 + Double(i) * 2.4)
                    let baseR: CGFloat = r * 0.78
                    let tipR: CGFloat = r * CGFloat(0.94 + 0.06 * flick)
                    let perp: Double = a + Double.pi / 2
                    let wdt: CGFloat = r * 0.10
                    let bx: CGFloat = cx + CGFloat(cos(a)) * baseR
                    let by: CGFloat = cy + CGFloat(sin(a)) * baseR
                    let tx: CGFloat = cx + CGFloat(cos(a)) * tipR
                    let ty: CGFloat = cy + CGFloat(sin(a)) * tipR
                    let px: CGFloat = CGFloat(cos(perp)) * wdt
                    let py: CGFloat = CGFloat(sin(perp)) * wdt
                    var fl = Path()
                    fl.move(to: CGPoint(x: bx + px, y: by + py))
                    fl.addQuadCurve(to: CGPoint(x: tx, y: ty),
                                    control: CGPoint(x: bx + px * 0.5, y: by + py * 0.5))
                    fl.addQuadCurve(to: CGPoint(x: bx - px, y: by - py),
                                    control: CGPoint(x: bx - px * 0.5, y: by - py * 0.5))
                    fl.closeSubpath()
                    let flameAlpha: Double = 0.55 * (0.6 + 0.4 * flick)
                    fctx.fill(fl, with: .color(Color(red: 1.0, green: 0.42, blue: 0.08).opacity(flameAlpha)))
                }

                // The circle the star is drawn in.
                let ringR: CGFloat = r * 0.80
                let ring = Path(ellipseIn: CGRect(x: cx - ringR, y: cy - ringR, width: ringR * 2, height: ringR * 2))
                ctx.stroke(ring, with: .color(Color(red: 1.0, green: 0.50, blue: 0.12).opacity(0.85)),
                           lineWidth: max(1, r * 0.045))

                // The star: five points on the circle, joined every other one.
                var pts: [CGPoint] = []
                for k in 0..<5 {
                    let a: Double = Double.pi / 2 + Double(k) * 2 * Double.pi / 5      // one point straight down
                    pts.append(CGPoint(x: cx + CGFloat(cos(a)) * ringR, y: cy + CGFloat(sin(a)) * ringR))
                }
                let order: [Int] = [0, 2, 4, 1, 3]
                var star = Path()
                star.move(to: pts[order[0]])
                for k in 1..<5 { star.addLine(to: pts[order[k]]) }
                star.closeSubpath()
                let pulse: Double = 0.85 + 0.15 * sin(t * 1.1)
                fctx.stroke(star, with: .color(Color(red: 1.0, green: 0.30, blue: 0.05).opacity(0.35 * pulse)),
                            style: StrokeStyle(lineWidth: max(2.5, r * 0.16), lineJoin: .round))
                ctx.stroke(star, with: .color(Color(red: 1.0, green: 0.55, blue: 0.14)),
                           style: StrokeStyle(lineWidth: max(1.2, r * 0.06), lineJoin: .round))
                ctx.stroke(star, with: .color(Color(red: 1.0, green: 0.92, blue: 0.60).opacity(0.90)),
                           style: StrokeStyle(lineWidth: max(0.5, r * 0.02), lineJoin: .round))

                // A flare travelling slowly along the star's lines.
                // Once round the whole star in about 22 s (was 8 s).
                let prog: Double = (t * 0.045).truncatingRemainder(dividingBy: 1.0) * 5
                let seg: Int = min(4, Int(prog))
                let f: CGFloat = CGFloat(prog - Double(seg))
                let from = pts[order[seg]]
                let to = pts[order[(seg + 1) % 5]]
                let flare = CGPoint(x: from.x + (to.x - from.x) * f, y: from.y + (to.y - from.y) * f)
                let flareR: CGFloat = r * 0.13
                fctx.fill(Path(ellipseIn: CGRect(x: flare.x - flareR, y: flare.y - flareR,
                                                 width: flareR * 2, height: flareR * 2)),
                          with: .radialGradient(Gradient(colors: [
                            Color(red: 1.0, green: 0.90, blue: 0.55).opacity(0.80), .clear]),
                            center: flare, startRadius: 0, endRadius: flareR))

                // The dark heart of the star — the target.
                let heartR: CGFloat = r * 0.25
                let heart = Path(ellipseIn: CGRect(x: cx - heartR, y: cy - heartR, width: heartR * 2, height: heartR * 2))
                ctx.fill(heart, with: .radialGradient(Gradient(colors: [
                            Color.black, Color(red: 0.06, green: 0.01, blue: 0.01)]),
                            center: center, startRadius: 0, endRadius: heartR))
                ctx.stroke(heart, with: .color(Color(red: 1.0, green: 0.50, blue: 0.12).opacity(0.65)),
                           lineWidth: max(0.6, r * 0.022))
            }
        }
    }

    /// Halo goal (Heavens bundle) — a radiant golden halo with slowly rotating
    /// light rays over a soft heavenly glow.  Reduce Motion freezes the rays.
    private var heavensHaloGoal: some View {
        TimelineView(.animation(minimumInterval: cosmeticMotion.frameInterval(nil), paused: cosmeticMotion.isPaused(reduceMotion: reduceMotion))) { timeline in
            Canvas { ctx, size in
                let t: Double  = heroTime ?? (reduceMotion ? 0 : timeline.date.timeIntervalSinceReferenceDate)
                let w  = size.width, h = size.height
                let cx = w / 2, cy = h / 2
                let r  = min(w, h) / 2 * 0.95

                // Heavenly background glow.
                ctx.fill(
                    Path(ellipseIn: CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2)),
                    with: .radialGradient(Gradient(colors: [
                        Color(red: 1.00, green: 0.99, blue: 0.92).opacity(0.95),
                        Color(red: 0.80, green: 0.90, blue: 1.00).opacity(0.55),
                        Color(red: 0.65, green: 0.80, blue: 1.00).opacity(0.0),
                    ]),
                    center: CGPoint(x: cx, y: cy), startRadius: 0, endRadius: r))

                // Rotating sunburst rays.
                var rctx = ctx
                rctx.blendMode = .plusLighter
                let rays  = 12
                let pulse = 1.0 + 0.05 * sin(t * 2)
                for i in 0..<rays {
                    let a      = Double(i) / Double(rays) * 2 * .pi + t * 0.25
                    let innerR = r * 0.30
                    let outerR = r * pulse
                    let perp   = a + .pi / 2
                    let half   = r * 0.05
                    let ix = cx + CGFloat(cos(a)) * innerR, iy = cy + CGFloat(sin(a)) * innerR
                    let ox = cx + CGFloat(cos(a)) * outerR, oy = cy + CGFloat(sin(a)) * outerR
                    var ray = Path()
                    ray.move(to: CGPoint(x: ix + CGFloat(cos(perp)) * half, y: iy + CGFloat(sin(perp)) * half))
                    ray.addLine(to: CGPoint(x: ox, y: oy))
                    ray.addLine(to: CGPoint(x: ix - CGFloat(cos(perp)) * half, y: iy - CGFloat(sin(perp)) * half))
                    ray.closeSubpath()
                    rctx.fill(ray, with: .color(Color(red: 1.0, green: 0.95, blue: 0.70).opacity(0.18)))
                }

                // Golden halo ring with a bright inner highlight.
                let haloR = r * 0.55
                let haloRect = CGRect(x: cx - haloR, y: cy - haloR, width: haloR * 2, height: haloR * 2)
                ctx.stroke(Path(ellipseIn: haloRect),
                           with: .color(Color(red: 1.0, green: 0.84, blue: 0.35)),
                           lineWidth: max(2, r * 0.10))
                ctx.stroke(Path(ellipseIn: haloRect),
                           with: .color(Color(red: 1.0, green: 0.97, blue: 0.80).opacity(0.9)),
                           lineWidth: max(1, r * 0.04))
            }
        }
    }

    /// Doodle goal (Paper World bundle) — a hand-drawn pencil bullseye on cream
    /// paper.  The rings wobble (seeded, stable) so they read as sketched, not
    /// printed, and crowd closer toward the center so it looks deep.  Static —
    /// no animation.
    private var doodleGoal: some View {
        Canvas { ctx, size in
            let w  = size.width, h = size.height
            let cx = w / 2, cy = h / 2
            let r  = min(w, h) / 2 * 0.95
            let lead = Color(red: 0.22, green: 0.22, blue: 0.26)

            // Cream paper disc.
            ctx.fill(Path(ellipseIn: CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2)),
                     with: .color(Color(red: 0.97, green: 0.96, blue: 0.90)))

            // Concentric wobbly pencil rings.  The gaps shrink toward the
            // center (0.30, 0.20, 0.13, 0.08 of the radius) and the inner
            // rings draw a little thinner, so the bullseye reads as a hole
            // receding into the paper.
            let fracs: [CGFloat] = [0.92, 0.62, 0.42, 0.29, 0.21]
            for (ri, frac) in fracs.enumerated() {
                let rr: CGFloat  = r * frac
                let seg = 60
                let wobAmp: CGFloat = r * 0.02 * min(1, frac / 0.6)
                var ring = Path()
                for s in 0...seg {
                    let a   = Double(s) / Double(seg) * 2 * .pi
                    let wob = sin(a * 5 + Double(ri) * 2.1) * 0.5 + sin(a * 9 + Double(ri)) * 0.5
                    let rad: CGFloat = rr + CGFloat(wob) * wobAmp
                    let p   = CGPoint(x: cx + CGFloat(cos(a)) * rad, y: cy + CGFloat(sin(a)) * rad)
                    if s == 0 { ring.move(to: p) } else { ring.addLine(to: p) }
                }
                let lineW: CGFloat = max(1.0, r * 0.045 * (0.55 + 0.45 * frac / 0.92))
                ctx.stroke(ring, with: .color(lead.opacity(0.85)),
                           style: StrokeStyle(lineWidth: lineW, lineCap: .round, lineJoin: .round))
            }

            // Filled centre dot.
            let dotR = r * 0.12
            ctx.fill(Path(ellipseIn: CGRect(x: cx - dotR, y: cy - dotR, width: dotR * 2, height: dotR * 2)),
                     with: .color(lead.opacity(0.9)))
        }
    }

    // — Quality round: Winter —
    /// Frost goal (Winter) — a frozen pond seen from above: a lumpy snow bank
    /// around the rim, a ring of blue ice scored with cracks and a large
    /// six-armed frost crystal, and a round hole of dark open water in the
    /// middle where the ball finishes.  A few glints twinkle slowly on the
    /// ice; nothing else moves.  Still under Reduce Motion.
    private var frostGoal: some View {
        TimelineView(.animation(minimumInterval: cosmeticMotion.frameInterval(1.0 / 20.0),
                                paused: reduceMotion || cosmeticMotion.isPaused(reduceMotion: reduceMotion))) { timeline in
            Canvas { ctx, size in
                let t: Double = heroTime ?? (reduceMotion ? 0.0 : timeline.date.timeIntervalSinceReferenceDate)
                let cx: CGFloat = size.width / 2, cy: CGFloat = size.height / 2
                let R: CGFloat = min(size.width, size.height) / 2 * 0.95
                let c = CGPoint(x: cx, y: cy)
                func disc(_ r: CGFloat) -> Path {
                    Path(ellipseIn: CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2))
                }
                func polar(_ a: Double, _ r: CGFloat) -> CGPoint {
                    CGPoint(x: cx + CGFloat(cos(a)) * r, y: cy + CGFloat(sin(a)) * r)
                }

                // Snow bank: a soft white rim built from overlapping drifts.
                ctx.fill(disc(R * 0.94), with: .color(Color(red: 0.86, green: 0.91, blue: 0.99)))
                for k in 0..<14 {
                    let a: Double = Double(k) / 14.0 * 2.0 * Double.pi + 0.2
                    let lump: CGFloat = R * CGFloat(0.13 + 0.03 * Double((k * 7) % 3))
                    let pt = polar(a, R * 0.86)
                    ctx.fill(Path(ellipseIn: CGRect(x: pt.x - lump, y: pt.y - lump, width: lump * 2, height: lump * 2)),
                             with: .radialGradient(Gradient(colors: [.white, Color(red: 0.84, green: 0.90, blue: 0.99)]),
                                                   center: CGPoint(x: pt.x - lump * 0.3, y: pt.y - lump * 0.3),
                                                   startRadius: 0, endRadius: lump))
                }

                // The ice sheet.
                ctx.fill(disc(R * 0.76), with: .radialGradient(Gradient(colors: [
                    Color(red: 0.36, green: 0.62, blue: 0.90), Color(red: 0.62, green: 0.82, blue: 0.98),
                    Color(red: 0.84, green: 0.94, blue: 1.00)]), center: c, startRadius: R * 0.30, endRadius: R * 0.76))
                ctx.stroke(disc(R * 0.76), with: .color(Color(red: 0.50, green: 0.70, blue: 0.94).opacity(0.8)),
                           lineWidth: max(0.8, R * 0.025))

                // Hairline cracks running out from the hole.
                for k in 0..<7 {
                    let a: Double = Double(k) / 7.0 * 2.0 * Double.pi + 0.45
                    var crack = Path()
                    crack.move(to: polar(a, R * 0.40))
                    crack.addLine(to: polar(a + 0.10, R * 0.54))
                    crack.addLine(to: polar(a - 0.04, R * 0.64))
                    crack.addLine(to: polar(a + 0.07, R * 0.74))
                    ctx.stroke(crack, with: .color(Color.white.opacity(0.55)), lineWidth: max(0.5, R * 0.014))
                }

                // The frost crystal: six arms with barbs, lying on the ice.
                var crystal = Path()
                for k in 0..<6 {
                    let a: Double = Double(k) / 6.0 * 2.0 * Double.pi - Double.pi / 2.0
                    crystal.move(to: polar(a, R * 0.40))
                    crystal.addLine(to: polar(a, R * 0.72))
                    for f: CGFloat in [0.52, 0.63] {
                        let base = polar(a, R * f)
                        for sgn in [0.9, -0.9] {
                            crystal.move(to: base)
                            crystal.addLine(to: CGPoint(x: base.x + CGFloat(cos(a + sgn)) * R * 0.10,
                                                        y: base.y + CGFloat(sin(a + sgn)) * R * 0.10))
                        }
                    }
                }
                ctx.stroke(crystal, with: .color(Color(red: 0.30, green: 0.52, blue: 0.86).opacity(0.35)),
                           style: StrokeStyle(lineWidth: max(1.6, R * 0.07), lineCap: .round))
                ctx.stroke(crystal, with: .color(Color.white.opacity(0.95)),
                           style: StrokeStyle(lineWidth: max(0.9, R * 0.035), lineCap: .round))

                // Open water: the clear round center where the ball finishes.
                ctx.fill(disc(R * 0.36), with: .radialGradient(Gradient(colors: [
                    Color(red: 0.03, green: 0.09, blue: 0.24), Color(red: 0.08, green: 0.24, blue: 0.52)]),
                    center: c, startRadius: 0, endRadius: R * 0.36))
                ctx.stroke(disc(R * 0.36), with: .color(Color.white.opacity(0.95)), lineWidth: max(1, R * 0.05))
                ctx.stroke(disc(R * 0.30), with: .color(Color(red: 0.55, green: 0.80, blue: 1.0).opacity(0.35)),
                           lineWidth: max(0.5, R * 0.015))

                // Slow glints on the ice (each on its own phase).
                let glints: [(Double, CGFloat, Double)] = [(0.6, 0.60, 0.0), (2.5, 0.66, 1.7), (4.1, 0.56, 3.3), (5.4, 0.68, 4.6)]
                for (a, rr, ph) in glints {
                    let tw: Double = pow(max(0.0, sin(t * 0.9 + ph)), 2.0)
                    guard tw > 0.03 else { continue }
                    let g = polar(a, R * rr)
                    let gs: CGFloat = R * 0.10 * CGFloat(0.5 + 0.5 * tw)
                    var star = Path()
                    star.move(to: CGPoint(x: g.x - gs, y: g.y)); star.addLine(to: CGPoint(x: g.x + gs, y: g.y))
                    star.move(to: CGPoint(x: g.x, y: g.y - gs)); star.addLine(to: CGPoint(x: g.x, y: g.y + gs))
                    ctx.stroke(star, with: .color(Color.white.opacity(0.95 * tw)),
                               style: StrokeStyle(lineWidth: max(0.6, R * 0.02), lineCap: .round))
                }
            }
        }
    }

    // — Quality round: Champion —
    /// Winner's Circle goal (Champion) — a gold laurel wreath (two branches
    /// tied with a crimson ribbon at the foot, open at the crown) around a
    /// polished gold ring and a round crimson-velvet center where the ball
    /// finishes.  A soft gleam travels slowly around the wreath; the wreath
    /// itself never moves.  Still under Reduce Motion.
    private var winnersCircleGoal: some View {
        TimelineView(.animation(minimumInterval: cosmeticMotion.frameInterval(1.0 / 20.0),
                                paused: reduceMotion || cosmeticMotion.isPaused(reduceMotion: reduceMotion))) { timeline in
            Canvas { ctx, size in
                let t: Double = heroTime ?? (reduceMotion ? 0.0 : timeline.date.timeIntervalSinceReferenceDate)
                let cx: CGFloat = size.width / 2, cy: CGFloat = size.height / 2
                let R: CGFloat = min(size.width, size.height) / 2 * 0.95
                let c = CGPoint(x: cx, y: cy)
                func disc(_ r: CGFloat) -> Path {
                    Path(ellipseIn: CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2))
                }
                let goldHi = Color(red: 1.00, green: 0.92, blue: 0.56)
                let goldMid = Color(red: 0.92, green: 0.72, blue: 0.24)
                let goldLo = Color(red: 0.56, green: 0.38, blue: 0.08)

                // Dark bronze bed the wreath lies on.
                ctx.fill(disc(R), with: .radialGradient(Gradient(colors: [
                    Color(red: 0.34, green: 0.22, blue: 0.06), Color(red: 0.15, green: 0.09, blue: 0.03)]),
                    center: c, startRadius: R * 0.4, endRadius: R))

                // The wreath: two branches of nine leaves climbing from the
                // foot (bottom) to the crown (top), leaves alternating in/out.
                let gleamAngle: Double = t * 0.35
                let leafLen: CGFloat = R * 0.24, leafWid: CGFloat = R * 0.095
                for branch in 0..<2 {
                    let dir: Double = branch == 0 ? 1.0 : -1.0
                    for k in 0..<9 {
                        // 90° is the foot (y grows downward); climb ±158° to the crown.
                        let f: Double = (Double(k) + 0.6) / 9.6
                        let a: Double = Double.pi / 2.0 + dir * f * 2.76
                        let inward: Bool = k % 2 == 1
                        let rr: CGFloat = R * (inward ? 0.74 : 0.84)
                        let pos = CGPoint(x: cx + CGFloat(cos(a)) * rr, y: cy + CGFloat(sin(a)) * rr)
                        // Leaves point along the climb, tipped in or out.
                        let heading: Double = a + dir * (Double.pi / 2.0) + (inward ? dir * 0.55 : -dir * 0.45)
                        var leafCtx = ctx
                        leafCtx.translateBy(x: pos.x, y: pos.y)
                        leafCtx.rotate(by: .radians(heading))
                        var leaf = Path()
                        leaf.move(to: CGPoint(x: -leafLen * 0.5, y: 0))
                        leaf.addQuadCurve(to: CGPoint(x: leafLen * 0.5, y: 0), control: CGPoint(x: 0, y: -leafWid))
                        leaf.addQuadCurve(to: CGPoint(x: -leafLen * 0.5, y: 0), control: CGPoint(x: 0, y: leafWid))
                        // Gleam: brighter where the travelling light is.
                        let d: Double = abs(atan2(sin(a - gleamAngle), cos(a - gleamAngle)))
                        let gleam: Double = max(0.0, 1.0 - d / 0.9)
                        leafCtx.fill(leaf, with: .linearGradient(Gradient(colors: [goldHi, goldMid, goldLo]),
                                                                 startPoint: CGPoint(x: 0, y: -leafWid),
                                                                 endPoint: CGPoint(x: 0, y: leafWid)))
                        leafCtx.fill(leaf, with: .color(Color.white.opacity(0.35 * gleam)))
                        leafCtx.stroke(leaf, with: .color(goldLo.opacity(0.9)), lineWidth: max(0.5, R * 0.014))
                        var vein = Path()
                        vein.move(to: CGPoint(x: -leafLen * 0.42, y: 0))
                        vein.addLine(to: CGPoint(x: leafLen * 0.42, y: 0))
                        leafCtx.stroke(vein, with: .color(goldLo.opacity(0.55)), lineWidth: max(0.4, R * 0.010))
                    }
                }

                // Crimson ribbon knot at the foot of the wreath.
                let foot = CGPoint(x: cx, y: cy + R * 0.80)
                let kw: CGFloat = R * 0.13
                for sgn in [CGFloat(-1), 1] {
                    var tail = Path()
                    tail.move(to: foot)
                    tail.addLine(to: CGPoint(x: foot.x + sgn * kw * 1.5, y: foot.y + kw * 0.9))
                    tail.addLine(to: CGPoint(x: foot.x + sgn * kw * 0.6, y: foot.y + kw * 1.2))
                    tail.closeSubpath()
                    ctx.fill(tail, with: .color(Color(red: 0.60, green: 0.06, blue: 0.12)))
                }
                ctx.fill(Path(ellipseIn: CGRect(x: foot.x - kw * 0.55, y: foot.y - kw * 0.45, width: kw * 1.1, height: kw * 0.9)),
                         with: .color(Color(red: 0.82, green: 0.12, blue: 0.18)))

                // Polished gold ring.
                ctx.stroke(disc(R * 0.56), with: .linearGradient(Gradient(colors: [goldHi, goldMid, goldLo, goldMid]),
                                                                 startPoint: CGPoint(x: cx - R * 0.56, y: cy - R * 0.56),
                                                                 endPoint: CGPoint(x: cx + R * 0.56, y: cy + R * 0.56)),
                           lineWidth: max(1.5, R * 0.09))
                ctx.stroke(disc(R * 0.605), with: .color(goldLo.opacity(0.8)), lineWidth: max(0.5, R * 0.012))

                // The winner's circle: crimson velvet, the clear center.
                ctx.fill(disc(R * 0.515), with: .radialGradient(Gradient(colors: [
                    Color(red: 0.78, green: 0.12, blue: 0.18), Color(red: 0.52, green: 0.05, blue: 0.10),
                    Color(red: 0.30, green: 0.02, blue: 0.06)]),
                    center: CGPoint(x: cx - R * 0.10, y: cy - R * 0.12), startRadius: 0, endRadius: R * 0.56))
                ctx.stroke(disc(R * 0.515), with: .color(Color.black.opacity(0.35)), lineWidth: max(0.5, R * 0.014))
                // A soft sheen on the velvet that breathes very slightly.
                let sheen: Double = 0.16 + 0.05 * sin(t * 0.8)
                ctx.fill(Path(ellipseIn: CGRect(x: cx - R * 0.34, y: cy - R * 0.40, width: R * 0.44, height: R * 0.26)),
                         with: .radialGradient(Gradient(colors: [Color.white.opacity(sheen), .clear]),
                                               center: CGPoint(x: cx - R * 0.12, y: cy - R * 0.27),
                                               startRadius: 0, endRadius: R * 0.26))
            }
        }
    }

    /// Soccer Net goal (Soccer bundle) — a goal mouth: a square white net over a
    /// dark interior with a green grass strip, framed by two posts + crossbar.
    /// Static — no animation.
    private var soccerNetGoal: some View {
        Canvas { ctx, size in
            var ctx = ctx
            let w  = size.width, h = size.height
            let cx = w / 2, cy = h / 2
            let r  = min(w, h) / 2 * 0.95
            let circle = Path(ellipseIn: CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2))
            ctx.clip(to: circle)

            // Dark goal-mouth interior + grass strip across the bottom.
            ctx.fill(circle, with: .color(Color(red: 0.12, green: 0.14, blue: 0.18)))
            ctx.fill(Path(CGRect(x: cx - r, y: cy + r * 0.52, width: r * 2, height: r * 0.9)),
                     with: .color(Color(red: 0.30, green: 0.60, blue: 0.26)))

            // Square net mesh — thin white lines.
            let net   = Color.white.opacity(0.62)
            let cells = 7
            let step  = (r * 2) / CGFloat(cells)
            for k in 0...cells {
                let x = cx - r + CGFloat(k) * step
                var v = Path(); v.move(to: CGPoint(x: x, y: cy - r)); v.addLine(to: CGPoint(x: x, y: cy + r))
                ctx.stroke(v, with: .color(net), lineWidth: 1)
                let y = cy - r + CGFloat(k) * step
                var hz = Path(); hz.move(to: CGPoint(x: cx - r, y: y)); hz.addLine(to: CGPoint(x: cx + r, y: y))
                ctx.stroke(hz, with: .color(net), lineWidth: 1)
            }

            // White goal frame — two posts + crossbar.
            let postW  = max(2.5, r * 0.13)
            let frame  = Color.white
            let topY   = cy - r * 0.72
            let botY   = cy + r * 0.72
            let leftX  = cx - r * 0.80
            let rightX = cx + r * 0.80
            ctx.fill(Path(CGRect(x: leftX, y: topY, width: postW, height: botY - topY)), with: .color(frame))
            ctx.fill(Path(CGRect(x: rightX - postW, y: topY, width: postW, height: botY - topY)), with: .color(frame))
            ctx.fill(Path(CGRect(x: leftX, y: topY, width: rightX - leftX, height: postW)), with: .color(frame))
        }
    }

    private var archeryTargetGoal: some View {
        TimelineView(.animation(minimumInterval: cosmeticMotion.frameInterval(nil), paused: cosmeticMotion.isPaused(reduceMotion: reduceMotion))) { timeline in
            Canvas { ctx, size in
                let t: Double      = (heroTime ?? timeline.date.timeIntervalSinceReferenceDate)
                let breathe = 1.0 + sin(t * 1.3) * 0.025   // gentle ±2.5%
                let cx      = size.width  / 2
                let cy      = size.height / 2
                let maxR    = min(size.width, size.height) / 2 * 0.95 * breathe

                // Bands from outermost to innermost — radius is a
                // fraction of maxR.  Standard archery target order.
                let bands: [(fraction: Double, color: Color)] = [
                    (1.00, Color.white),
                    (0.80, Color.black),
                    (0.60, Color(red: 0.30, green: 0.55, blue: 0.95)), // blue
                    (0.40, Color(red: 0.92, green: 0.20, blue: 0.20)), // red
                    (0.22, Color(red: 1.00, green: 0.86, blue: 0.20)), // yellow bullseye
                ]

                // Filled concentric circles (largest first so smaller
                // bands paint on top).
                for band in bands {
                    let r = maxR * band.fraction
                    ctx.fill(
                        Path(ellipseIn: CGRect(x: cx - r, y: cy - r,
                                               width: r * 2, height: r * 2)),
                        with: .color(band.color)
                    )
                }

                // Outer rim — darker stroke around the whole target.
                ctx.stroke(
                    Path(ellipseIn: CGRect(x: cx - maxR, y: cy - maxR,
                                           width: maxR * 2, height: maxR * 2)),
                    with: .color(Color.black.opacity(0.55)),
                    lineWidth: 1.4
                )

                // Thin dark dividers between each band — separates the
                // colours cleanly even at small sizes.
                for band in bands.dropFirst() {
                    let r = maxR * band.fraction
                    ctx.stroke(
                        Path(ellipseIn: CGRect(x: cx - r, y: cy - r,
                                               width: r * 2, height: r * 2)),
                        with: .color(Color.black.opacity(0.35)),
                        lineWidth: 0.7
                    )
                }

                // Central pinpoint — "aim here" cue inside the bullseye.
                let dotR = maxR * 0.05
                ctx.fill(
                    Path(ellipseIn: CGRect(x: cx - dotR, y: cy - dotR,
                                           width: dotR * 2, height: dotR * 2)),
                    with: .color(Color.black.opacity(0.7))
                )

                // Soft top-left highlight gives the target subtle depth
                // (reads as light catching a slightly-domed disc).
                ctx.fill(
                    Path(ellipseIn: CGRect(x: cx - maxR, y: cy - maxR,
                                           width: maxR * 2, height: maxR * 2)),
                    with: .radialGradient(
                        Gradient(colors: [Color.white.opacity(0.18), .clear]),
                        center: CGPoint(x: cx - maxR * 0.30, y: cy - maxR * 0.30),
                        startRadius: 0,
                        endRadius: maxR * 0.95
                    )
                )
            }
        }
    }

    // ── Distinct bespoke portals for the former "particle" goals ─────────
    // Each goal now has its own unique art instead of sharing rainbowHole.

    /// Galaxy — two spiral arms of stars winding around a bright core.
    private var galaxyGoal: some View {
        TimelineView(.animation(minimumInterval: cosmeticMotion.frameInterval(nil), paused: cosmeticMotion.isPaused(reduceMotion: reduceMotion))) { tl in
            Canvas { ctx, size in
                let t: Double  = heroTime ?? (reduceMotion ? 0 : tl.date.timeIntervalSinceReferenceDate)
                let cx = size.width / 2, cy = size.height / 2
                let r  = min(size.width, size.height) / 2 * 0.95
                ctx.fill(Path(ellipseIn: CGRect(x: cx-r, y: cy-r, width: r*2, height: r*2)),
                    with: .radialGradient(Gradient(colors: [Color(red:0.10,green:0.06,blue:0.22), Color(red:0.02,green:0.01,blue:0.06)]),
                        center: CGPoint(x: cx, y: cy), startRadius: 0, endRadius: r))
                var g = ctx; g.blendMode = .plusLighter
                for arm in 0..<2 {
                    let base = Double(arm) * .pi + t * 0.3
                    for i in 0..<40 {
                        let f = Double(i) / 40.0
                        let ang = base + f * 3.2
                        let rad = r * CGFloat(f)
                        let px = cx + CGFloat(cos(ang)) * rad
                        let py = cy + CGFloat(sin(ang)) * rad
                        let sz: CGFloat = 1.2 + 2.0 * (1 - CGFloat(f))
                        let hue: Double = 0.60 + 0.15 * sin(f * 6 + t)
                        g.fill(Path(ellipseIn: CGRect(x: px-sz, y: py-sz, width: sz*2, height: sz*2)),
                            with: .color(Color(hue: hue, saturation: 0.6, brightness: 1).opacity(0.8 * (1 - f) + 0.2)))
                    }
                }
                let cr = r * 0.28
                g.fill(Path(ellipseIn: CGRect(x: cx-cr, y: cy-cr, width: cr*2, height: cr*2)),
                    with: .radialGradient(Gradient(colors: [Color.white.opacity(0.95), Color(red:0.8,green:0.7,blue:1).opacity(0.4), .clear]),
                        center: CGPoint(x: cx, y: cy), startRadius: 0, endRadius: cr))
            }
        }
        .clipShape(Circle())
    }

    /// Crystal — radiating angular facets that shimmer in icy blue.
    private var crystalGoal: some View {
        TimelineView(.animation(minimumInterval: cosmeticMotion.frameInterval(nil), paused: cosmeticMotion.isPaused(reduceMotion: reduceMotion))) { tl in
            Canvas { ctx, size in
                let t: Double  = heroTime ?? (reduceMotion ? 0 : tl.date.timeIntervalSinceReferenceDate)
                let cx = size.width / 2, cy = size.height / 2
                let r  = min(size.width, size.height) / 2 * 0.95
                ctx.fill(Path(ellipseIn: CGRect(x: cx-r, y: cy-r, width: r*2, height: r*2)),
                    with: .color(Color(red:0.03,green:0.08,blue:0.12)))
                var g = ctx; g.blendMode = .plusLighter
                let facets = 8
                for i in 0..<facets {
                    let a0 = Double(i) / Double(facets) * 2 * .pi
                    let a1 = Double(i+1) / Double(facets) * 2 * .pi
                    var p = Path()
                    p.move(to: CGPoint(x: cx, y: cy))
                    p.addLine(to: CGPoint(x: cx + CGFloat(cos(a0)) * r, y: cy + CGFloat(sin(a0)) * r))
                    p.addLine(to: CGPoint(x: cx + CGFloat(cos(a1)) * r, y: cy + CGFloat(sin(a1)) * r))
                    p.closeSubpath()
                    let shimmer = 0.3 + 0.5 * (0.5 + 0.5 * sin(t * 2 + Double(i) * 1.3))
                    g.fill(p, with: .color(Color(red:0.5,green:0.85,blue:1.0).opacity(0.16 + 0.24 * shimmer)))
                    g.stroke(p, with: .color(Color.white.opacity(0.25)), lineWidth: 0.6)
                }
                let cr = r * 0.20
                g.fill(Path(ellipseIn: CGRect(x: cx-cr, y: cy-cr, width: cr*2, height: cr*2)),
                    with: .radialGradient(Gradient(colors: [Color.white.opacity(0.9), .clear]),
                        center: CGPoint(x: cx, y: cy), startRadius: 0, endRadius: cr))
            }
        }
        .clipShape(Circle())
    }

    /// Flame — a ring of dancing flames around a dark mouth.
    private var flameGoal: some View {
        TimelineView(.animation(minimumInterval: cosmeticMotion.frameInterval(nil), paused: cosmeticMotion.isPaused(reduceMotion: reduceMotion))) { tl in
            Canvas { ctx, size in
                let t: Double  = heroTime ?? (reduceMotion ? 0 : tl.date.timeIntervalSinceReferenceDate)
                let cx = size.width / 2, cy = size.height / 2
                let r  = min(size.width, size.height) / 2 * 0.95
                ctx.fill(Path(ellipseIn: CGRect(x: cx-r, y: cy-r, width: r*2, height: r*2)),
                    with: .radialGradient(Gradient(colors: [Color(red:0.18,green:0.04,blue:0.0), Color(red:0.03,green:0.0,blue:0.0)]),
                        center: CGPoint(x: cx, y: cy), startRadius: 0, endRadius: r))
                var g = ctx; g.blendMode = .plusLighter
                let n = 14
                for i in 0..<n {
                    let a = Double(i) / Double(n) * 2 * .pi
                    let flick = 0.6 + 0.4 * sin(t * 7 + Double(i) * 1.9)
                    let baseR = r * 0.55
                    let tipR  = r * (0.78 + 0.30 * flick)
                    let perp = a + .pi/2
                    let w = r * 0.11
                    let bx = cx + CGFloat(cos(a)) * baseR, by = cy + CGFloat(sin(a)) * baseR
                    let tx = cx + CGFloat(cos(a)) * tipR,  ty = cy + CGFloat(sin(a)) * tipR
                    var fl = Path()
                    fl.move(to: CGPoint(x: bx + CGFloat(cos(perp))*w, y: by + CGFloat(sin(perp))*w))
                    fl.addQuadCurve(to: CGPoint(x: tx, y: ty), control: CGPoint(x: bx + CGFloat(cos(perp))*w*0.4, y: by + CGFloat(sin(perp))*w*0.4))
                    fl.addQuadCurve(to: CGPoint(x: bx - CGFloat(cos(perp))*w, y: by - CGFloat(sin(perp))*w), control: CGPoint(x: bx - CGFloat(cos(perp))*w*0.4, y: by - CGFloat(sin(perp))*w*0.4))
                    fl.closeSubpath()
                    g.fill(fl, with: .color(Color(red:1.0,green:0.55,blue:0.12).opacity(0.5 * flick)))
                }
                let cr = r * 0.42
                ctx.fill(Path(ellipseIn: CGRect(x: cx-cr, y: cy-cr, width: cr*2, height: cr*2)),
                    with: .color(Color(red:0.05,green:0.0,blue:0.0)))
            }
        }
        .clipShape(Circle())
    }

    /// Blossom (Bloom) — one cherry blossom, open on a dark garden bed.  Two
    /// whorls of five notched petals (pale at the tip, deep pink at the
    /// base, each with a fine center vein) lie over five green sepals; a
    /// ring of gold-tipped stamens stands around the dark-rose heart, which is
    /// the place the ball finishes.  The flower turns very slowly (one turn
    /// in about 50 s) and breathes open by a few percent on a 7-second
    /// period.  Holds still under Reduce Motion.
    private var blossomGoal: some View {
        elementGoalClock { t in
            Canvas { ctx, size in
                let cx: CGFloat = size.width / 2, cy: CGFloat = size.height / 2
                let R: CGFloat = min(size.width, size.height) / 2 * 0.95
                let c = CGPoint(x: cx, y: cy)
                func disc(_ r: CGFloat) -> Path {
                    Path(ellipseIn: CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2))
                }
                func polar(_ a: Double, _ r: CGFloat) -> CGPoint {
                    CGPoint(x: cx + CGFloat(cos(a)) * r, y: cy + CGFloat(sin(a)) * r)
                }
                // Dark bed, so the pinks glow.
                ctx.fill(disc(R), with: .radialGradient(Gradient(colors: [
                    Color(red: 0.24, green: 0.07, blue: 0.14), Color(red: 0.08, green: 0.03, blue: 0.06)]),
                    center: c, startRadius: 0, endRadius: R))

                let turn: Double = t * (2.0 * .pi / 50.0)
                let open: CGFloat = 1.0 + 0.035 * CGFloat(sin(t * (2.0 * .pi / 7.0)))

                // Sepals peeking out between the outer petals.
                for k in 0..<5 {
                    let a: Double = turn + (Double(k) + 0.5) / 5.0 * 2.0 * .pi
                    var sepal = Path()
                    sepal.move(to: polar(a - 0.20, R * 0.30))
                    sepal.addQuadCurve(to: polar(a, R * 0.80), control: polar(a - 0.16, R * 0.62))
                    sepal.addQuadCurve(to: polar(a + 0.20, R * 0.30), control: polar(a + 0.16, R * 0.62))
                    sepal.closeSubpath()
                    ctx.fill(sepal, with: .color(Color(red: 0.24, green: 0.46, blue: 0.24)))
                }

                // One notched petal pointing along `a`, reaching `reach`.
                func petal(_ g: GraphicsContext, _ a: Double, _ reach: CGFloat, _ half: Double,
                           _ tip: Color, _ base: Color) {
                    let root: CGFloat = R * 0.16
                    var p = Path()
                    p.move(to: polar(a, root))
                    p.addCurve(to: polar(a - half * 0.50, reach),
                               control1: polar(a - half * 1.25, reach * 0.42),
                               control2: polar(a - half * 1.05, reach * 0.94))
                    p.addQuadCurve(to: polar(a, reach * 0.86), control: polar(a - half * 0.14, reach * 0.97))
                    p.addQuadCurve(to: polar(a + half * 0.50, reach), control: polar(a + half * 0.14, reach * 0.97))
                    p.addCurve(to: polar(a, root),
                               control1: polar(a + half * 1.05, reach * 0.94),
                               control2: polar(a + half * 1.25, reach * 0.42))
                    p.closeSubpath()
                    g.fill(p.offsetBy(dx: R * 0.012, dy: R * 0.022),
                           with: .color(Color(red: 0.10, green: 0.01, blue: 0.05).opacity(0.40)))
                    g.fill(p, with: .radialGradient(Gradient(colors: [base, base, tip]),
                                                    center: c, startRadius: root, endRadius: reach))
                    var vein = Path()
                    vein.move(to: polar(a, root * 1.5))
                    vein.addLine(to: polar(a, reach * 0.72))
                    g.stroke(vein, with: .color(Color(red: 0.80, green: 0.30, blue: 0.48).opacity(0.50)),
                               lineWidth: max(0.5, R * 0.014))
                }
                for k in 0..<5 {
                    petal(ctx, turn + Double(k) / 5.0 * 2.0 * .pi, R * 0.93 * open, 0.60,
                          Color(red: 1.00, green: 0.88, blue: 0.93), Color(red: 0.96, green: 0.56, blue: 0.72))
                }
                for k in 0..<5 {
                    petal(ctx, turn + (Double(k) + 0.5) / 5.0 * 2.0 * .pi, R * 0.66 * open, 0.52,
                          Color(red: 1.00, green: 0.80, blue: 0.88), Color(red: 0.92, green: 0.42, blue: 0.62))
                }

                // The heart: a dark-rose cup inside a ring of gold-tipped stamens.
                let cup: CGFloat = R * 0.27
                ctx.fill(disc(cup), with: .radialGradient(Gradient(colors: [
                    Color(red: 0.26, green: 0.03, blue: 0.12), Color(red: 0.52, green: 0.10, blue: 0.26)]),
                    center: c, startRadius: 0, endRadius: cup))
                ctx.stroke(disc(cup), with: .color(Color(red: 1.00, green: 0.80, blue: 0.86).opacity(0.85)),
                           lineWidth: max(0.8, R * 0.03))
                for k in 0..<12 {
                    let a: Double = turn * 1.0 + Double(k) / 12.0 * 2.0 * .pi + 0.13
                    let far: CGFloat = cup * (k % 2 == 0 ? 1.34 : 1.18)
                    var filament = Path()
                    filament.move(to: polar(a, cup * 0.92))
                    filament.addLine(to: polar(a, far))
                    ctx.stroke(filament, with: .color(Color(red: 1.00, green: 0.90, blue: 0.70).opacity(0.80)),
                               lineWidth: max(0.5, R * 0.012))
                    let ar: CGFloat = max(0.8, R * 0.030)
                    let ap = polar(a, far)
                    ctx.fill(Path(ellipseIn: CGRect(x: ap.x - ar, y: ap.y - ar, width: ar * 2, height: ar * 2)),
                             with: .color(Color(red: 1.00, green: 0.82, blue: 0.30)))
                }
            }
        }
        .clipShape(Circle())
    }

    /// Mosaic — a ring of small multi-coloured tiles around a dark centre.
    private var mosaicGoal: some View {
        TimelineView(.animation(minimumInterval: cosmeticMotion.frameInterval(nil), paused: cosmeticMotion.isPaused(reduceMotion: reduceMotion))) { tl in
            Canvas { ctx, size in
                let t: Double  = heroTime ?? (reduceMotion ? 0 : tl.date.timeIntervalSinceReferenceDate)
                let cx = size.width / 2, cy = size.height / 2
                let r  = min(size.width, size.height) / 2 * 0.95
                ctx.fill(Path(ellipseIn: CGRect(x: cx-r, y: cy-r, width: r*2, height: r*2)),
                    with: .color(Color(red:0.06,green:0.06,blue:0.08)))
                let rings = 3
                for ring in 1...rings {
                    let rad = r * (0.35 + 0.55 * CGFloat(ring) / CGFloat(rings))
                    let count = 8 + ring * 4
                    for i in 0..<count {
                        let a = Double(i) / Double(count) * 2 * .pi + Double(ring) * 0.4
                        let px = cx + CGFloat(cos(a)) * rad, py = cy + CGFloat(sin(a)) * rad
                        let hue = (Double(i) / Double(count) + Double(ring) * 0.2).truncatingRemainder(dividingBy: 1.0)
                        let tw = 0.6 + 0.4 * sin(t * 2 + Double(i) + Double(ring))
                        let s = r * 0.09
                        ctx.fill(Path(roundedRect: CGRect(x: px-s, y: py-s, width: s*2, height: s*2), cornerRadius: s*0.3),
                            with: .color(Color(hue: hue, saturation: 0.7, brightness: 0.95).opacity(0.55 + 0.4 * tw)))
                    }
                }
            }
        }
        .clipShape(Circle())
    }

    /// Ripple (Ocean) — a still pool where a drop has just fallen.  The water
    /// is deep navy at the edge and lightens toward the middle; three rings
    /// travel out from the center, each a pale crest with a darker trough
    /// behind it, taking about nine seconds to cross and fading as they
    /// widen.  The bright point where the drop fell is the target.  The old
    /// version sent a ring out every half second; this one is calm.  Holds
    /// still under Reduce Motion.
    private var rippleGoal: some View {
        elementGoalClock { t in
            Canvas { ctx, size in
                let cx: CGFloat = size.width / 2, cy: CGFloat = size.height / 2
                let r: CGFloat = min(size.width, size.height) / 2 * 0.95
                let c = CGPoint(x: cx, y: cy)
                func disc(_ d: CGFloat) -> Path {
                    Path(ellipseIn: CGRect(x: cx - d, y: cy - d, width: d * 2, height: d * 2))
                }
                ctx.fill(disc(r), with: .radialGradient(Gradient(stops: [
                    .init(color: Color(red: 0.34, green: 0.74, blue: 0.86), location: 0.00),
                    .init(color: Color(red: 0.10, green: 0.42, blue: 0.62), location: 0.38),
                    .init(color: Color(red: 0.04, green: 0.20, blue: 0.38), location: 0.78),
                    .init(color: Color(red: 0.02, green: 0.09, blue: 0.20), location: 1.00)]),
                    center: c, startRadius: 0, endRadius: r))
                // The pool's edge.
                ctx.stroke(disc(r * 0.975), with: .color(Color(red: 0.72, green: 0.92, blue: 0.98).opacity(0.55)),
                           lineWidth: max(0.8, r * 0.03))

                let rings: Int = 3
                for i in 0..<rings {
                    let phase: Double = (t / 9.0 + Double(i) / Double(rings)).truncatingRemainder(dividingBy: 1.0)
                    let rr: CGFloat = r * CGFloat(0.22 + 0.72 * phase)
                    // Fades in as it leaves the middle, out as it nears the edge.
                    let rise: Double = min(1.0, phase / 0.12)
                    let op: Double = rise * (1.0 - phase) * 0.80
                    let w: CGFloat = max(1, r * CGFloat(0.060 - 0.030 * phase))
                    ctx.stroke(disc(rr + w * 0.9), with: .color(Color(red: 0.01, green: 0.08, blue: 0.20).opacity(op * 0.55)),
                               lineWidth: w)
                    ctx.stroke(disc(rr), with: .color(Color(red: 0.80, green: 0.96, blue: 1.00).opacity(op)),
                               lineWidth: w)
                }

                // Where the drop fell: a soft glow, a bright point, one crisp glint.
                let breathe: Double = 0.90 + 0.10 * sin(t * (2.0 * .pi / 4.5))
                ctx.fill(disc(r * 0.26), with: .radialGradient(Gradient(colors: [
                    Color(red: 0.86, green: 0.98, blue: 1.00).opacity(0.85 * breathe),
                    Color(red: 0.50, green: 0.86, blue: 0.96).opacity(0.30), .clear]),
                    center: c, startRadius: 0, endRadius: r * 0.26))
                ctx.fill(disc(r * 0.085), with: .color(Color.white.opacity(0.95)))
                let gr: CGFloat = r * 0.03
                ctx.fill(Path(ellipseIn: CGRect(x: cx - r * 0.10 - gr, y: cy - r * 0.11 - gr,
                                                width: gr * 2, height: gr * 2)),
                         with: .color(Color.white.opacity(0.80)))
            }
        }
        .clipShape(Circle())
    }

    /// Vinyl (Nightclub) — a record on the turntable, seen from above.  Black
    /// vinyl with fine grooves in bands (the gaps between tracks), a magenta
    /// label with a cyan stripe and the spindle hole at its center — the
    /// label is the target.  Two soft wedges of light lie across the grooves
    /// and stay put while the record turns under them, once in about 24
    /// seconds; only the label's stripe and one faint scuff show the turning.
    /// Holds still under Reduce Motion.
    private var vinylGoal: some View {
        elementGoalClock { t in
            Canvas { ctx, size in
                let cx: CGFloat = size.width / 2, cy: CGFloat = size.height / 2
                let R: CGFloat = min(size.width, size.height) / 2 * 0.95
                let c = CGPoint(x: cx, y: cy)
                func disc(_ d: CGFloat) -> Path {
                    Path(ellipseIn: CGRect(x: cx - d, y: cy - d, width: d * 2, height: d * 2))
                }
                func polar(_ a: Double, _ d: CGFloat) -> CGPoint {
                    CGPoint(x: cx + CGFloat(cos(a)) * d, y: cy + CGFloat(sin(a)) * d)
                }
                let spin: Double = t * (2.0 * .pi / 24.0)

                // The record.
                ctx.fill(disc(R), with: .radialGradient(Gradient(colors: [
                    Color(red: 0.10, green: 0.10, blue: 0.12), Color(red: 0.03, green: 0.03, blue: 0.04)]),
                    center: c, startRadius: R * 0.3, endRadius: R))
                // Grooves: fine rings, with wider dark gaps between the tracks.
                let grooveCount: Int = 22
                for g in 0..<grooveCount {
                    let u: CGFloat = CGFloat(g) / CGFloat(grooveCount - 1)
                    let gr: CGFloat = R * (0.42 + 0.53 * u)
                    let gap: Bool = g % 6 == 5
                    ctx.stroke(disc(gr), with: .color(gap ? Color.black.opacity(0.70)
                                                          : Color.white.opacity(0.085)),
                               lineWidth: gap ? max(0.8, R * 0.022) : max(0.4, R * 0.008))
                }
                // Light lying across the grooves: two opposite wedges, fixed.
                var sheen = ctx
                var grooveBand = Path()
                grooveBand.addEllipse(in: CGRect(x: cx - R * 0.97, y: cy - R * 0.97, width: R * 1.94, height: R * 1.94))
                grooveBand.addEllipse(in: CGRect(x: cx - R * 0.40, y: cy - R * 0.40, width: R * 0.80, height: R * 0.80))
                sheen.clip(to: grooveBand, style: FillStyle(eoFill: true))
                for base in [-2.25, 0.89] {
                    var wedge = Path()
                    wedge.move(to: c)
                    wedge.addArc(center: c, radius: R, startAngle: .radians(base - 0.20),
                                 endAngle: .radians(base + 0.20), clockwise: false)
                    wedge.closeSubpath()
                    sheen.fill(wedge, with: .radialGradient(Gradient(colors: [
                        Color.white.opacity(0.0), Color.white.opacity(0.20), Color.white.opacity(0.06)]),
                        center: c, startRadius: R * 0.35, endRadius: R))
                }
                // One faint scuff that rides round with the record.
                var scuff = Path()
                scuff.addArc(center: c, radius: R * 0.74, startAngle: .radians(spin + 0.4),
                             endAngle: .radians(spin + 0.75), clockwise: false)
                ctx.stroke(scuff, with: .color(Color.white.opacity(0.10)), lineWidth: max(0.5, R * 0.012))
                // Rim.
                ctx.stroke(disc(R * 0.985), with: .color(Color.white.opacity(0.18)), lineWidth: max(0.6, R * 0.02))

                // The label: the bright center the ball rolls onto.
                let label: CGFloat = R * 0.37
                ctx.fill(disc(label), with: .radialGradient(Gradient(colors: [
                    Color(red: 1.00, green: 0.40, blue: 0.74), Color(red: 0.80, green: 0.14, blue: 0.52)]),
                    center: polar(-2.3, label * 0.3), startRadius: 0, endRadius: label * 1.1))
                ctx.stroke(disc(label), with: .color(Color.white.opacity(0.50)), lineWidth: max(0.6, R * 0.018))
                ctx.stroke(disc(label * 0.74), with: .color(Color(red: 0.50, green: 0.06, blue: 0.32).opacity(0.60)),
                           lineWidth: max(0.5, R * 0.012))
                // A cyan stripe across the label turns with the record.
                var stripe = Path()
                stripe.addArc(center: c, radius: label * 0.52, startAngle: .radians(spin - 0.9),
                              endAngle: .radians(spin + 0.9), clockwise: false)
                ctx.stroke(stripe, with: .color(Color(red: 0.36, green: 0.92, blue: 1.00).opacity(0.90)),
                           style: StrokeStyle(lineWidth: max(1, label * 0.16), lineCap: .round))
                var stripe2 = Path()
                stripe2.addArc(center: c, radius: label * 0.52, startAngle: .radians(spin + .pi - 0.35),
                               endAngle: .radians(spin + .pi + 0.35), clockwise: false)
                ctx.stroke(stripe2, with: .color(Color.white.opacity(0.70)),
                           style: StrokeStyle(lineWidth: max(0.8, label * 0.08), lineCap: .round))
                // Spindle hole.
                ctx.fill(disc(R * 0.075), with: .color(Color(red: 0.02, green: 0.02, blue: 0.03)))
                ctx.stroke(disc(R * 0.075), with: .color(Color.white.opacity(0.45)), lineWidth: max(0.5, R * 0.012))
            }
        }
        .clipShape(Circle())
    }

    /// Comet — white-blue streaks whirling around a glowing core.
    private var cometGoal: some View {
        TimelineView(.animation(minimumInterval: cosmeticMotion.frameInterval(nil), paused: cosmeticMotion.isPaused(reduceMotion: reduceMotion))) { tl in
            Canvas { ctx, size in
                let t: Double  = heroTime ?? (reduceMotion ? 0 : tl.date.timeIntervalSinceReferenceDate)
                let cx = size.width / 2, cy = size.height / 2
                let r  = min(size.width, size.height) / 2 * 0.95
                ctx.fill(Path(ellipseIn: CGRect(x: cx-r, y: cy-r, width: r*2, height: r*2)),
                    with: .color(Color(red:0.01,green:0.02,blue:0.05)))
                var g = ctx; g.blendMode = .plusLighter
                let streaks = 5
                for i in 0..<streaks {
                    let a = Double(i) / Double(streaks) * 2 * .pi + t * 1.1
                    let rad = r * 0.78
                    let hx = cx + CGFloat(cos(a)) * rad, hy = cy + CGFloat(sin(a)) * rad
                    var trail = Path()
                    trail.move(to: CGPoint(x: hx, y: hy))
                    for k in 1...10 {
                        let kk = Double(k)
                        let aa = a - kk * 0.10
                        let rr = rad * CGFloat(1 - kk * 0.06)
                        trail.addLine(to: CGPoint(x: cx + CGFloat(cos(aa)) * rr, y: cy + CGFloat(sin(aa)) * rr))
                    }
                    g.stroke(trail, with: .color(Color(red:0.75,green:0.9,blue:1.0).opacity(0.6)),
                             style: StrokeStyle(lineWidth: r * 0.06, lineCap: .round))
                    g.fill(Path(ellipseIn: CGRect(x: hx-r*0.06, y: hy-r*0.06, width: r*0.12, height: r*0.12)),
                           with: .color(Color.white.opacity(0.95)))
                }
                let cr = r * 0.22
                g.fill(Path(ellipseIn: CGRect(x: cx-cr, y: cy-cr, width: cr*2, height: cr*2)),
                    with: .radialGradient(Gradient(colors: [Color(red:0.85,green:0.95,blue:1.0).opacity(0.9), .clear]),
                        center: CGPoint(x: cx, y: cy), startRadius: 0, endRadius: cr))
            }
        }
        .clipShape(Circle())
    }

    /// Neon — concentric glowing neon tubes flickering while their hues cycle
    /// through the full spectrum (each tube offset so the set always spans
    /// several colours), plus a bright highlight that orbits each tube like
    /// current racing round the glass.  At t=0 (Reduce Motion) the hues sit
    /// on the classic magenta/cyan pair and the orbiting highlight is
    /// skipped, so the frozen frame matches the original two-hue sign.
    private var neonGoal: some View {
        TimelineView(.animation(minimumInterval: cosmeticMotion.frameInterval(1.0 / 20.0), paused: cosmeticMotion.isPaused(reduceMotion: reduceMotion))) { tl in
            Canvas { ctx, size in
                let t: Double  = heroTime ?? (reduceMotion ? 0 : tl.date.timeIntervalSinceReferenceDate)
                let cx = size.width / 2, cy = size.height / 2
                let r  = min(size.width, size.height) / 2 * 0.95
                ctx.fill(Path(ellipseIn: CGRect(x: cx-r, y: cy-r, width: r*2, height: r*2)), with: .color(.black))
                var g = ctx; g.blendMode = .plusLighter
                for i in 0..<4 {
                    let rr = r * CGFloat(0.30 + 0.20 * Double(i))
                    // A slow, shallow glow swell (was a fast 8 rad/s flicker,
                    // which read as strobing next to the ball).
                    let flick: Double = 0.88 + 0.12 * sin(t * 1.1 + Double(i) * 1.6)
                    // Two hues only, the Neon set's pair: magenta (~0.88) and
                    // cyan (~0.52).  Each tube sways a little around its own
                    // hue (period ~40 s) and never leaves it, so the goal stays
                    // in the set's palette (quality standard R3).
                    let hueBase: Double = (i % 2 == 0) ? 0.88 : 0.52
                    let hueSway: Double = 0.025 * sin(t * 0.16 + Double(i) * 1.3)
                    let hue: Double = (hueBase + hueSway + 1.0).truncatingRemainder(dividingBy: 1.0)
                    let col = Color(hue: hue, saturation: 0.92, brightness: 1.0)
                    g.stroke(Path(ellipseIn: CGRect(x: cx-rr, y: cy-rr, width: rr*2, height: rr*2)),
                             with: .color(col.opacity(0.25 * flick)), lineWidth: r * 0.16)
                    g.stroke(Path(ellipseIn: CGRect(x: cx-rr, y: cy-rr, width: rr*2, height: rr*2)),
                             with: .color(col.opacity(0.9 * flick)), lineWidth: r * 0.04)

                    // Traveling highlight — a short soft arc gliding round the
                    // tube.  Every ring turns the SAME way and slowly, so the
                    // goal no longer counter-rotates against itself.  Motion-only.
                    if !reduceMotion {
                        // One lap in about 26 s (was 18 s).
                        let a0: Double = t * 0.24 + Double(i) * 1.7
                        var hi = Path()
                        hi.addArc(center: CGPoint(x: cx, y: cy), radius: rr,
                                  startAngle: .radians(a0), endAngle: .radians(a0 + 0.55),
                                  clockwise: false)
                        g.stroke(hi, with: .color(Color.white.opacity(0.32 * flick)),
                                 style: StrokeStyle(lineWidth: r * 0.05, lineCap: .round))
                    }
                }
                // The target: a pure black disc inside the innermost tube.
                let coreR: CGFloat = r * 0.24
                ctx.fill(Path(ellipseIn: CGRect(x: cx - coreR, y: cy - coreR, width: coreR * 2, height: coreR * 2)),
                         with: .color(.black))
            }
        }
        .clipShape(Circle())
    }

    /// Eclipse — a black disc ringed by a slowly-pulsing golden corona.
    private var eclipseGoal: some View {
        TimelineView(.animation(minimumInterval: cosmeticMotion.frameInterval(nil), paused: cosmeticMotion.isPaused(reduceMotion: reduceMotion))) { tl in
            Canvas { ctx, size in
                let t: Double  = heroTime ?? (reduceMotion ? 0 : tl.date.timeIntervalSinceReferenceDate)
                let cx = size.width / 2, cy = size.height / 2
                let r  = min(size.width, size.height) / 2 * 0.95
                let pulse = 1.0 + 0.06 * sin(t * 1.6)
                ctx.fill(Path(ellipseIn: CGRect(x: cx-r, y: cy-r, width: r*2, height: r*2)), with: .color(Color(red:0.02,green:0.02,blue:0.05)))
                var g = ctx; g.blendMode = .plusLighter
                let glowR = r * CGFloat(pulse)
                g.fill(Path(ellipseIn: CGRect(x: cx-glowR, y: cy-glowR, width: glowR*2, height: glowR*2)),
                    with: .radialGradient(Gradient(stops: [
                        .init(color: Color(red:1.0,green:0.82,blue:0.38).opacity(0.0), location: 0.50),
                        .init(color: Color(red:1.0,green:0.82,blue:0.38).opacity(0.5), location: 0.66),
                        .init(color: Color(red:1.0,green:0.6,blue:0.15).opacity(0.0), location: 0.95)]),
                        center: CGPoint(x: cx, y: cy), startRadius: 0, endRadius: glowR))
                let ringR = r * 0.60
                ctx.stroke(Path(ellipseIn: CGRect(x: cx-ringR, y: cy-ringR, width: ringR*2, height: ringR*2)),
                           with: .color(Color(red:1.0,green:0.86,blue:0.42).opacity(0.95)), lineWidth: r * 0.06)
                let cr = r * 0.55
                ctx.fill(Path(ellipseIn: CGRect(x: cx-cr, y: cy-cr, width: cr*2, height: cr*2)), with: .color(Color(red:0.01,green:0.01,blue:0.03)))
            }
        }
        .clipShape(Circle())
    }

    /// Plasma — jagged electric arcs writhing out of a white-hot core.
    private var plasmaGoal: some View {
        TimelineView(.animation(minimumInterval: cosmeticMotion.frameInterval(nil), paused: cosmeticMotion.isPaused(reduceMotion: reduceMotion))) { tl in
            Canvas { ctx, size in
                let t: Double  = heroTime ?? (reduceMotion ? 0 : tl.date.timeIntervalSinceReferenceDate)
                let cx = size.width / 2, cy = size.height / 2
                let r  = min(size.width, size.height) / 2 * 0.95
                ctx.fill(Path(ellipseIn: CGRect(x: cx-r, y: cy-r, width: r*2, height: r*2)),
                    with: .radialGradient(Gradient(colors: [Color(red:0.18,green:0.04,blue:0.28), Color(red:0.04,green:0.0,blue:0.08)]),
                        center: CGPoint(x: cx, y: cy), startRadius: 0, endRadius: r))
                var g = ctx; g.blendMode = .plusLighter
                let arcs = 6
                for i in 0..<arcs {
                    let a = Double(i) / Double(arcs) * 2 * .pi + t * 0.8
                    var p = Path()
                    p.move(to: CGPoint(x: cx, y: cy))
                    for k in 1...6 {
                        let f = Double(k) / 6.0
                        let aa = a + sin(t * 9 + Double(i) * 3 + Double(k) * 2.0) * 0.25
                        let rr = r * 0.9 * CGFloat(f)
                        p.addLine(to: CGPoint(x: cx + CGFloat(cos(aa)) * rr, y: cy + CGFloat(sin(aa)) * rr))
                    }
                    g.stroke(p, with: .color(Color(red:0.8,green:0.5,blue:1.0).opacity(0.7)),
                             style: StrokeStyle(lineWidth: r * 0.03, lineCap: .round, lineJoin: .round))
                }
                let cr = r * 0.20
                g.fill(Path(ellipseIn: CGRect(x: cx-cr, y: cy-cr, width: cr*2, height: cr*2)),
                    with: .radialGradient(Gradient(colors: [Color.white.opacity(0.9), Color(red:0.7,green:0.4,blue:1).opacity(0.3), .clear]),
                        center: CGPoint(x: cx, y: cy), startRadius: 0, endRadius: cr))
            }
        }
        .clipShape(Circle())
    }

    /// Mirage — shimmering wavy heat-haze bands over warm desert gold.
    private var mirageGoal: some View {
        TimelineView(.animation(minimumInterval: cosmeticMotion.frameInterval(nil), paused: cosmeticMotion.isPaused(reduceMotion: reduceMotion))) { tl in
            Canvas { ctx, size in
                let t: Double  = heroTime ?? (reduceMotion ? 0 : tl.date.timeIntervalSinceReferenceDate)
                let cx = size.width / 2, cy = size.height / 2
                let r  = min(size.width, size.height) / 2 * 0.95
                ctx.fill(Path(ellipseIn: CGRect(x: cx-r, y: cy-r, width: r*2, height: r*2)),
                    with: .radialGradient(Gradient(colors: [Color(red:1.0,green:0.85,blue:0.45), Color(red:0.6,green:0.35,blue:0.08)]),
                        center: CGPoint(x: cx, y: cy), startRadius: 0, endRadius: r))
                var g = ctx; g.blendMode = .plusLighter
                let bands = 7
                for i in 0..<bands {
                    let yy = cy - r + r * 2 * CGFloat(i) / CGFloat(bands - 1)
                    var p = Path()
                    p.move(to: CGPoint(x: cx - r, y: yy))
                    for k in 0...12 {
                        let fx = Double(k) / 12.0
                        let x = cx - r + r * 2 * CGFloat(fx)
                        let wob = sin(fx * 6 + t * 2 + Double(i)) * Double(r) * 0.04
                        p.addLine(to: CGPoint(x: x, y: yy + CGFloat(wob)))
                    }
                    g.stroke(p, with: .color(Color(red:1.0,green:0.95,blue:0.7).opacity(0.22)), lineWidth: r * 0.03)
                }
            }
        }
        .clipShape(Circle())
    }

    /// Prism — a glass triangle fanning a white beam into a spectrum.
    private var prismGoal: some View {
        TimelineView(.animation(minimumInterval: cosmeticMotion.frameInterval(nil), paused: cosmeticMotion.isPaused(reduceMotion: reduceMotion))) { tl in
            Canvas { ctx, size in
                let t: Double  = heroTime ?? (reduceMotion ? 0 : tl.date.timeIntervalSinceReferenceDate)
                let cx = size.width / 2, cy = size.height / 2
                let r  = min(size.width, size.height) / 2 * 0.95
                ctx.fill(Path(ellipseIn: CGRect(x: cx-r, y: cy-r, width: r*2, height: r*2)), with: .color(Color(red:0.06,green:0.06,blue:0.09)))
                var g = ctx; g.blendMode = .plusLighter
                let beams = 7
                for i in 0..<beams {
                    let hue = Double(i) / Double(beams)
                    let spread = (Double(i) - Double(beams - 1) / 2) * 0.12
                    let a = Double.pi / 2 + spread + sin(t * 0.6) * 0.05
                    let bx = cx + CGFloat(cos(a)) * r, by = cy + CGFloat(sin(a)) * r
                    var p = Path(); p.move(to: CGPoint(x: cx, y: cy)); p.addLine(to: CGPoint(x: bx, y: by))
                    g.stroke(p, with: .color(Color(hue: hue, saturation: 0.9, brightness: 1).opacity(0.5)), lineWidth: r * 0.08)
                }
                var tri = Path()
                tri.move(to: CGPoint(x: cx, y: cy - r * 0.45))
                tri.addLine(to: CGPoint(x: cx - r * 0.4, y: cy + r * 0.25))
                tri.addLine(to: CGPoint(x: cx + r * 0.4, y: cy + r * 0.25))
                tri.closeSubpath()
                ctx.fill(tri, with: .color(Color.white.opacity(0.18)))
                ctx.stroke(tri, with: .color(Color.white.opacity(0.8)), lineWidth: 1.2)
            }
        }
        .clipShape(Circle())
    }

    /// Obsidian — dark volcanic glass with faint facets and a gliding sheen.
    private var obsidianGoal: some View {
        TimelineView(.animation(minimumInterval: cosmeticMotion.frameInterval(nil), paused: cosmeticMotion.isPaused(reduceMotion: reduceMotion))) { tl in
            Canvas { ctx, size in
                let t: Double  = heroTime ?? (reduceMotion ? 0 : tl.date.timeIntervalSinceReferenceDate)
                let cx = size.width / 2, cy = size.height / 2
                let r  = min(size.width, size.height) / 2 * 0.95
                ctx.fill(Path(ellipseIn: CGRect(x: cx-r, y: cy-r, width: r*2, height: r*2)),
                    with: .radialGradient(Gradient(colors: [Color(red:0.06,green:0.08,blue:0.18), Color(red:0.0,green:0.0,blue:0.02)]),
                        center: CGPoint(x: cx - r*0.3, y: cy - r*0.3), startRadius: 0, endRadius: r))
                for i in 0..<6 {
                    let a = Double(i) / 6.0 * .pi
                    var p = Path()
                    p.move(to: CGPoint(x: cx - CGFloat(cos(a)) * r, y: cy - CGFloat(sin(a)) * r))
                    p.addLine(to: CGPoint(x: cx + CGFloat(cos(a)) * r, y: cy + CGFloat(sin(a)) * r))
                    ctx.stroke(p, with: .color(Color(red:0.3,green:0.4,blue:0.7).opacity(0.18)), lineWidth: 0.8)
                }
                var g = ctx; g.blendMode = .plusLighter
                let off = CGFloat(sin(t * 0.8)) * r * 0.5
                var sheen = Path()
                sheen.move(to: CGPoint(x: cx - r*0.5 + off, y: cy - r))
                sheen.addLine(to: CGPoint(x: cx - r*0.2 + off, y: cy - r))
                sheen.addLine(to: CGPoint(x: cx + r*0.3 + off, y: cy + r))
                sheen.addLine(to: CGPoint(x: cx + off, y: cy + r))
                sheen.closeSubpath()
                g.fill(sheen, with: .color(Color(red:0.5,green:0.65,blue:1.0).opacity(0.18)))
            }
        }
        .clipShape(Circle())
    }

    /// Quasar — a white-hot core firing two counter-rotating energy jets,
    /// now with hot sparks streaming outward along each jet and an accretion
    /// disc that shimmers segment-by-segment as it slowly turns.  The sparks
    /// and shimmer are motion-only; at t=0 (Reduce Motion) the frozen frame
    /// is the original core + jets + plain ring.
    private var quasarGoal: some View {
        TimelineView(.animation(minimumInterval: cosmeticMotion.frameInterval(nil), paused: cosmeticMotion.isPaused(reduceMotion: reduceMotion))) { tl in
            Canvas { ctx, size in
                let t: Double  = heroTime ?? (reduceMotion ? 0 : tl.date.timeIntervalSinceReferenceDate)
                let cx = size.width / 2, cy = size.height / 2
                let r  = min(size.width, size.height) / 2 * 0.95
                ctx.fill(Path(ellipseIn: CGRect(x: cx-r, y: cy-r, width: r*2, height: r*2)), with: .color(Color(red:0.02,green:0.0,blue:0.05)))
                var g = ctx; g.blendMode = .plusLighter
                let ang = t * 0.5
                for dir in [CGFloat(1), -1] {
                    let ax = cx + CGFloat(cos(ang)) * r * dir
                    let ay = cy + CGFloat(sin(ang)) * r * dir
                    var jet = Path(); jet.move(to: CGPoint(x: cx, y: cy)); jet.addLine(to: CGPoint(x: ax, y: ay))
                    g.stroke(jet, with: .linearGradient(Gradient(colors: [Color(red:1.0,green:0.2,blue:0.9), Color(red:0.2,green:0.95,blue:1.0).opacity(0.0)]),
                        startPoint: CGPoint(x: cx, y: cy), endPoint: CGPoint(x: ax, y: ay)), style: StrokeStyle(lineWidth: r * 0.12, lineCap: .round))

                    // Jet sparks — hot flecks flung outward along the beam,
                    // fading as they outrun it.  Motion-only.
                    if !reduceMotion {
                        for s in 0..<5 {
                            let sPhase: Double = Double(s) * 0.2
                            let prog: Double = (t * 0.45 + sPhase).truncatingRemainder(dividingBy: 1.0)
                            let f: CGFloat = CGFloat(prog)
                            // Perpendicular scatter off the beam centreline.
                            let jog: Double = sin(t * 6.0 + Double(s) * 2.6) * 0.05
                            let px: CGFloat = cx + (ax - cx) * f + CGFloat(cos(ang + .pi / 2) * jog) * r * dir
                            let py: CGFloat = cy + (ay - cy) * f + CGFloat(sin(ang + .pi / 2) * jog) * r * dir
                            let fade: Double = sin(prog * .pi)
                            let sr: CGFloat = 1.2 + 1.2 * (1 - f)
                            g.fill(Path(ellipseIn: CGRect(x: px - sr, y: py - sr, width: sr * 2, height: sr * 2)),
                                   with: .color(Color(red: 0.75, green: 0.95, blue: 1.0).opacity(0.8 * fade)))
                        }
                    }
                }
                let rr = r * 0.45
                g.stroke(Path(ellipseIn: CGRect(x: cx-rr, y: cy-rr, width: rr*2, height: rr*2)),
                         with: .color(Color(red:0.2,green:0.9,blue:1.0).opacity(0.5)), lineWidth: r * 0.05)

                // Accretion shimmer — short arc segments riding the disc,
                // slowly orbiting while each glints on its own beat.
                if !reduceMotion {
                    let segs = 8
                    for k in 0..<segs {
                        let a0: Double = Double(k) / Double(segs) * 2 * .pi + t * 0.35
                        let glint: Double = 0.5 + 0.5 * sin(t * 2.6 + Double(k) * 1.3)
                        var seg = Path()
                        seg.addArc(center: CGPoint(x: cx, y: cy), radius: rr,
                                   startAngle: .radians(a0), endAngle: .radians(a0 + 0.34),
                                   clockwise: false)
                        g.stroke(seg,
                                 with: .color(Color(red: 0.85, green: 0.98, blue: 1.0).opacity(0.15 + 0.45 * glint)),
                                 style: StrokeStyle(lineWidth: r * 0.06, lineCap: .round))
                    }
                }
                let cr = r * 0.22
                g.fill(Path(ellipseIn: CGRect(x: cx-cr, y: cy-cr, width: cr*2, height: cr*2)),
                    with: .radialGradient(Gradient(colors: [Color.white, Color(red:1.0,green:0.4,blue:0.9).opacity(0.4), .clear]),
                        center: CGPoint(x: cx, y: cy), startRadius: 0, endRadius: cr))
            }
        }
        .clipShape(Circle())
    }

    private var rainbowHole: some View {
        // Style derived from the currently-equipped goal so each variant
        // looks visually distinct without needing its own renderer.
        let style = goal.holeStyle
        return TimelineView(.animation(minimumInterval: cosmeticMotion.frameInterval(nil), paused: cosmeticMotion.isPaused(reduceMotion: reduceMotion))) { timeline in
            Canvas { ctx, size in
                let t: Double    = heroTime ?? (reduceMotion ? 0.0 : timeline.date.timeIntervalSinceReferenceDate)
                let cx   = size.width  / 2
                let cy   = size.height / 2
                let maxR = (size.width / 2) * 0.90
                let ctr  = CGPoint(x: cx, y: cy)

                // ── Themed dark background ───────────────────────────────────
                ctx.fill(
                    Path(ellipseIn: CGRect(x: 0, y: 0, width: size.width, height: size.height)),
                    with: .color(style.bgColor.opacity(0.60))
                )

                // ── Rim shadow vignette — darkens toward the edge ────────────
                ctx.fill(
                    Path(ellipseIn: CGRect(x: 0, y: 0, width: size.width, height: size.height)),
                    with: .radialGradient(
                        Gradient(stops: [
                            .init(color: .clear,                       location: 0.55),
                            .init(color: Color.black.opacity(0.40),    location: 0.82),
                            .init(color: Color.black.opacity(0.65),    location: 1.00),
                        ]),
                        center: ctr,
                        startRadius: maxR * 0.55,
                        endRadius:   maxR * 1.02
                    )
                )

                // ── Three concentric particle rings ──────────────────────────
                // (count, radiusFraction, orbitalSpeedBase, minSize, maxSize)
                let rings: [(Int, Double, Double, Double, Double)] = [
                    (16, 0.88, 0.38, 2.6, 7.5),
                    (11, 0.58, 0.58, 2.2, 5.8),
                    (7,  0.28, 0.80, 1.6, 4.2),
                ]

                for (ringIdx, ring) in rings.enumerated() {
                    let (count, rFrac, speedBase, minSz, maxSz) = ring
                    for i in 0..<count {
                        let phase = Double(i) / Double(count)

                        let dir: Double = ringIdx % 2 == 0 ? 1 : -1
                        let speed: Double = dir * (speedBase + Double(i % 5) * 0.10)
                        let angle: Double = phase * 2 * Double.pi + t * speed

                        let breathe: Double = sin(t * 1.5 + phase * 5.8 + Double(ringIdx) * 1.1) * 0.10
                        let r = maxR * (rFrac + breathe)

                        let px = cx + cos(angle) * r
                        let py = cy + sin(angle) * r
                        let pCtr = CGPoint(x: px, y: py)

                        let hueOffset = Double(ringIdx) * 0.33
                        // Map the unbounded "raw" hue through the equipped
                        // goal's hueBase + hueRange so each goal occupies a
                        // distinct slice of the colour wheel.
                        let rawHue = (phase + t * 0.06 + hueOffset).truncatingRemainder(dividingBy: 1.0)
                        let hue = (style.hueBase + rawHue * style.hueRange).truncatingRemainder(dividingBy: 1.0)

                        let twinkFreq: Double = 2.8 + Double(i % 7) * 0.55
                        let twinkArg: Double = t * twinkFreq + phase * .pi * 3 + Double(ringIdx * 7)
                        let raw: Double = (sin(twinkArg) + 1) / 2
                        let twinkle: Double = pow(raw, 2.2)

                        let alpha: Double = 0.30 + twinkle * 0.70
                        let pR: CGFloat = CGFloat(minSz + twinkle * (maxSz - minSz))
                        let color = Color(hue: hue, saturation: style.saturation, brightness: 0.55 + twinkle * 0.45)

                        // Wide glow — radial gradient, bright centre → transparent
                        let gR = pR * 3.8
                        ctx.fill(
                            Path(ellipseIn: CGRect(x: px-gR, y: py-gR, width: gR*2, height: gR*2)),
                            with: .radialGradient(
                                Gradient(colors: [color.opacity(alpha * 0.40), .clear]),
                                center: pCtr, startRadius: 0, endRadius: gR
                            )
                        )

                        // Core dot — white hot centre → saturated hue → transparent edge
                        ctx.fill(
                            Path(ellipseIn: CGRect(x: px-pR, y: py-pR, width: pR*2, height: pR*2)),
                            with: .radialGradient(
                                Gradient(stops: [
                                    .init(color: Color.white.opacity(alpha),          location: 0.00),
                                    .init(color: color.opacity(alpha),                location: 0.45),
                                    .init(color: color.opacity(alpha * 0.15),         location: 1.00),
                                ]),
                                center: pCtr, startRadius: 0, endRadius: pR
                            )
                        )

                        // Sparkle cross at peak brightness
                        if twinkle > 0.60 {
                            let intensity = CGFloat((twinkle - 0.60) / 0.40)
                            let arm  = pR * 2.4 * intensity
                            let stem = CGFloat(0.85)
                            ctx.fill(
                                Path(CGRect(x: px-arm,    y: py-stem/2, width: arm*2,  height: stem)),
                                with: .color(Color.white.opacity(Double(intensity) * 0.90))
                            )
                            ctx.fill(
                                Path(CGRect(x: px-stem/2, y: py-arm,    width: stem,   height: arm*2)),
                                with: .color(Color.white.opacity(Double(intensity) * 0.90))
                            )
                        }
                    }
                }
            }
        }
        .clipShape(Circle())
        .shadow(color: .black.opacity(0.55), radius: 6, x: 0, y: 2)
    }
}

// ---------------------------------------------------------------------------
// StormArt — the weather shared by the six Storm pieces (ball, goal, trail,
// floor, pit, boundary), so they look like one storm: the same slowly rolling
// cloud, the same driving rain, and the same rare forked lightning.
//
// Lightning rules: a strike every 7–12 seconds per piece (each piece has its
// own seed, so they never flash in step), about half a second long, with a
// soft rise and decay and one fainter afterglow — never a strobe.  The bolt
// is a real fork: a jittered channel with thinner branches, different every
// strike.  Callers pass `still: true` under Reduce Motion (no flash at all).
// ---------------------------------------------------------------------------
enum StormArt {
    /// Pale yellow of the lightning's glow (the set's one warm color).
    static let glow = Color(red: 1.00, green: 0.92, blue: 0.58)
    static let core = Color(red: 1.00, green: 0.98, blue: 0.86)

    /// Seconds between strikes for a piece: 7…12.
    static func period(_ seed: Double) -> Double {
        7.0 + (seed * 37.0).truncatingRemainder(dividingBy: 5.0)
    }

    /// The flash at time `t`: its brightness (0 = dark) and which strike it
    /// is (so the bolt's shape changes every time).
    static func flash(_ t: Double, seed: Double) -> (level: Double, id: UInt64) {
        let p: Double = period(seed)
        let shifted: Double = max(0.0, t + seed * 13.0)
        let cycle: Double = (shifted / p).rounded(.down)
        let phase: Double = shifted - cycle * p
        let id: UInt64 = UInt64(cycle) &+ UInt64(seed * 1000.0)
        // One soft pulse per strike: an eased rise over 0.12 s, then a smooth
        // decay.  No second flicker and no hard on-off edge (quality
        // standard R6: rare events have a soft rise and fall, never a strobe).
        guard phase < 0.66 else { return (0.0, id) }
        let riseTime: Double = 0.12
        if phase < riseTime {
            let u: Double = phase / riseTime
            return (u * u * (3.0 - 2.0 * u), id)
        }
        return (min(1.0, exp(-(phase - riseTime) * 8.0)), id)
    }

    /// The strike a piece should draw now.  `frozen` (a still Shop tile)
    /// shows one fixed bolt; `still` (Reduce Motion) shows none.
    static func strike(_ t: Double, seed: Double, frozen: Bool, still: Bool) -> (level: Double, id: UInt64) {
        if frozen { return (0.80, UInt64(seed * 1000.0) &+ 4) }
        if still { return (0.0, 0) }
        return flash(t, seed: seed)
    }

    /// A forked bolt from `a` to `b`: the main channel and its branches.
    static func fork(from a: CGPoint, to b: CGPoint, seed: UInt64) -> (main: Path, twigs: Path) {
        var rng = SeededRNG(seed: seed &* 2654435761 &+ 77)
        let dx: CGFloat = b.x - a.x
        let dy: CGFloat = b.y - a.y
        let len: CGFloat = max(1, (dx * dx + dy * dy).squareRoot())
        let ux: CGFloat = dx / len
        let uy: CGFloat = dy / len
        let nx: CGFloat = -uy
        let ny: CGFloat = ux
        let segs = 9
        var pts: [CGPoint] = [a]
        for i in 1..<segs {
            let f: CGFloat = CGFloat(i) / CGFloat(segs)
            let j: CGFloat = CGFloat(rng.nextUnit() - 0.5) * len * 0.22
            pts.append(CGPoint(x: a.x + dx * f + nx * j, y: a.y + dy * f + ny * j))
        }
        pts.append(b)
        var main = Path()
        main.addLines(pts)
        var twigs = Path()
        for _ in 0..<3 {
            let start: Int = 2 + Int(rng.nextUnit() * Double(segs - 4))
            var q: CGPoint = pts[start]
            let side: CGFloat = rng.nextUnit() < 0.5 ? -1 : 1
            var reach: CGFloat = len * CGFloat(0.16 + 0.14 * rng.nextUnit())
            twigs.move(to: q)
            for _ in 0..<3 {
                let j: CGFloat = CGFloat(rng.nextUnit() - 0.3) * reach * 0.5
                let across: CGFloat = side * (reach * 0.40 + j)
                q = CGPoint(x: q.x + ux * reach * 0.45 + nx * across,
                            y: q.y + uy * reach * 0.45 + ny * across)
                twigs.addLine(to: q)
                reach *= 0.7
            }
        }
        return (main, twigs)
    }

    /// Draw a forked bolt with a soft glow, at brightness `level`.
    static func drawBolt(_ ctx: GraphicsContext, from a: CGPoint, to b: CGPoint,
                         seed: UInt64, level: Double, width: CGFloat) {
        guard level > 0.02 else { return }
        let bolt = fork(from: a, to: b, seed: seed)
        ctx.stroke(bolt.main, with: .color(glow.opacity(0.30 * level)),
                   style: StrokeStyle(lineWidth: width * 3.2, lineCap: .round, lineJoin: .round))
        ctx.stroke(bolt.main, with: .color(core.opacity(0.95 * level)),
                   style: StrokeStyle(lineWidth: width, lineCap: .round, lineJoin: .round))
        ctx.stroke(bolt.twigs, with: .color(core.opacity(0.70 * level)),
                   style: StrokeStyle(lineWidth: max(0.5, width * 0.55), lineCap: .round, lineJoin: .round))
    }

    /// Storm cloud billows — soft dark and light patches drifting slowly
    /// sideways across `rect` and wrapping round.  `speed` is points per
    /// second for the fastest billow.
    static func clouds(_ ctx: GraphicsContext, in rect: CGRect, t: Double, seed: UInt64, count: Int,
                       blob: CGFloat, speed: Double, lightAlpha: Double, darkAlpha: Double) {
        guard rect.width > 1, rect.height > 1, count > 0 else { return }
        var rng = SeededRNG(seed: seed)
        let span: Double = Double(rect.width + blob * 2)
        for i in 0..<count {
            let bx: Double = rng.nextUnit()
            let by: Double = rng.nextUnit()
            let size: CGFloat = blob * CGFloat(0.65 + 0.70 * rng.nextUnit())
            let v: Double = speed * (0.45 + 0.55 * rng.nextUnit())
            let bob: Double = rng.nextUnit() * Double.pi * 2.0
            var along: Double = (bx * span + v * t).truncatingRemainder(dividingBy: span)
            if along < 0 { along += span }
            let x: CGFloat = rect.minX - blob + CGFloat(along)
            let y: CGFloat = rect.minY + CGFloat(by) * rect.height + CGFloat(sin(t * 0.11 + bob)) * size * 0.10
            let dark: Bool = i % 3 != 0                    // two dark billows for every light one
            let col: Color = dark ? Color(red: 0.03, green: 0.03, blue: 0.06).opacity(darkAlpha)
                                  : Color(red: 0.86, green: 0.88, blue: 0.94).opacity(lightAlpha)
            ctx.fill(Path(ellipseIn: CGRect(x: x - size, y: y - size * 0.62, width: size * 2, height: size * 1.24)),
                     with: .radialGradient(Gradient(colors: [col, col.opacity(0)]),
                                           center: CGPoint(x: x, y: y), startRadius: 0, endRadius: size))
        }
    }

    /// Driving rain — short streaks slanting down and to the left across
    /// `rect`, wrapping round.  One stroked path, so it is cheap.
    static func rain(_ ctx: GraphicsContext, in rect: CGRect, t: Double, seed: UInt64, count: Int,
                     length: CGFloat, alpha: Double, speed: Double, width: CGFloat) {
        guard rect.width > 1, rect.height > 1, count > 0 else { return }
        var rng = SeededRNG(seed: seed)
        let spanY: Double = Double(rect.height + length)
        let spanX: Double = Double(rect.width + length)
        var streaks = Path()
        for _ in 0..<count {
            let bx: Double = rng.nextUnit()
            let by: Double = rng.nextUnit()
            let v: Double = speed * (0.75 + 0.50 * rng.nextUnit())
            let fy: Double = (by * spanY + v * t).truncatingRemainder(dividingBy: spanY)
            var fx: Double = (bx * spanX - 0.36 * v * t).truncatingRemainder(dividingBy: spanX)
            if fx < 0 { fx += spanX }
            let x: CGFloat = rect.minX + CGFloat(fx)
            let y: CGFloat = rect.minY + CGFloat(fy) - length
            streaks.move(to: CGPoint(x: x, y: y))
            streaks.addLine(to: CGPoint(x: x - length * 0.36, y: y + length))
        }
        var clipped = ctx
        clipped.clip(to: Path(rect))
        clipped.stroke(streaks, with: .color(Color(red: 0.80, green: 0.86, blue: 0.96).opacity(alpha)),
                       style: StrokeStyle(lineWidth: width, lineCap: .round))
    }
}

struct SeededRNG {
    private var state: UInt64
    init(seed: UInt64) { state = seed | 1 }
    mutating func next() -> UInt64 {
        state &*= 6364136223846793005
        state &+= 1442695040888963407
        return state
    }
    /// Returns a Double in [0, 1)
    mutating func nextUnit() -> Double {
        Double(next() >> 11) / Double(1 << 53)
    }
}

// ---------------------------------------------------------------------------
// Ball model
// ---------------------------------------------------------------------------
private struct Ball {
    var position: CGPoint
    var velocity: CGVector
}

// ---------------------------------------------------------------------------
// GoalBurstEvent — one-shot particle burst when ball reaches the goal.
// Holds the centre + start time so a TimelineView+Canvas can animate it.
// ---------------------------------------------------------------------------
struct GoalBurstEvent: Equatable {
    let center: CGPoint
    let start:  Date
    let tint:   Color = .white   // particles tinted along their own hue, white is unused fallback

    static func == (lhs: GoalBurstEvent, rhs: GoalBurstEvent) -> Bool {
        lhs.start == rhs.start && lhs.center == rhs.center
    }
}

// ---------------------------------------------------------------------------
// PitLandingEvent — one-shot reaction the moment the ball drops into a pit.
// The look is keyed to the equipped Pit (a water splash for Pond, an ember
// burst for Evil, a smoke poof for the rest …) so a higher-rarity pit feels
// alive when it swallows the ball.  A TimelineView+Canvas reads `start` to
// drive a brief, self-terminating animation.
// ---------------------------------------------------------------------------
struct PitLandingEvent: Equatable {
    let center: CGPoint
    let start:  Date
    let pit:    Pit

    static func == (lhs: PitLandingEvent, rhs: PitLandingEvent) -> Bool {
        lhs.start == rhs.start && lhs.center == rhs.center && lhs.pit == rhs.pit
    }
}

// ---------------------------------------------------------------------------
// BallMotion — CMMotionManager wrapper
// ---------------------------------------------------------------------------
@MainActor
final class BallMotion: ObservableObject {
    @Published var gravity: SIMD2<Float> = .zero

    private let manager  = CMMotionManager()
    private let queue    = OperationQueue()
    private let deadband: Float = 0.05

    func start() {
        guard manager.isDeviceMotionAvailable else { return }
        manager.deviceMotionUpdateInterval = 1.0 / 60.0
        manager.startDeviceMotionUpdates(to: queue) { [weak self] motion, _ in
            guard let self, let motion else { return }
            let gx  = Float(motion.gravity.x)
            let gy  = Float(-motion.gravity.y)
            let mag = sqrt(gx * gx + gy * gy)
            let result: SIMD2<Float> = (mag < self.deadband) ? .zero : SIMD2(gx, gy)
            Task { @MainActor in self.gravity = result }
        }
    }

    func stop() { manager.stopDeviceMotionUpdates() }
}

// ---------------------------------------------------------------------------
// PhysicsClock — CADisplayLink-backed tick source.
// More reliable than Timer.publish because it's hardware-vsync driven and
// resists starvation when other main-thread work (e.g. heavy Canvas redraws)
// is in flight.  Pinned to 60Hz so dt = 1/60 stays valid on ProMotion.
// ---------------------------------------------------------------------------
final class PhysicsClock: NSObject, ObservableObject {
    @Published private(set) var tickCount: Int = 0
    private var link: CADisplayLink?

    func start() {
        stop()
        let l = CADisplayLink(target: self, selector: #selector(fire(_:)))
        l.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 60, preferred: 60)
        l.add(to: .main, forMode: .common)
        link = l
    }

    func stop() {
        link?.invalidate()
        link = nil
    }

    @objc private func fire(_ link: CADisplayLink) {
        tickCount &+= 1
    }
}

// ---------------------------------------------------------------------------
// Haptics — thin wrapper around UIKit's feedback generators.
// All calls are no-ops when gameState.hapticsEnabled is false (the caller is
// responsible for that check; this keeps the helper stateless).
// ---------------------------------------------------------------------------
enum Haptics {
    static func light()   { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
    static func medium()  { UIImpactFeedbackGenerator(style: .medium).impactOccurred() }
    static func heavy()   { UIImpactFeedbackGenerator(style: .heavy).impactOccurred() }
    static func soft()    { UIImpactFeedbackGenerator(style: .soft).impactOccurred() }
    static func success() { UINotificationFeedbackGenerator().notificationOccurred(.success) }
    static func warning() { UINotificationFeedbackGenerator().notificationOccurred(.warning) }
    static func error()   { UINotificationFeedbackGenerator().notificationOccurred(.error) }
}

// ---------------------------------------------------------------------------
// BallSquash — animatable scale pair used by the squash-on-bounce
// keyframeAnimator.  Both axes are independently driven via KeyframeTrack
// so a horizontal pinch reads correctly even mid-bounce.
// ---------------------------------------------------------------------------
struct BallSquash: Animatable {
    var scaleX: CGFloat
    var scaleY: CGFloat
    static let identity = BallSquash(scaleX: 1, scaleY: 1)

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(scaleX, scaleY) }
        set { scaleX = newValue.first; scaleY = newValue.second }
    }
}

// ---------------------------------------------------------------------------
// GoalBurstView — one-shot rainbow burst at the goal location.
// Renders for ~0.75s after the event start, then draws nothing.
// ---------------------------------------------------------------------------
struct GoalBurstView: View {
    let event: GoalBurstEvent
    /// Equipped goal's accent colour — the burst matches the goal you reached.
    var accent: Color = .white
    private let lifetime: TimeInterval = 0.75
    private let particleCount = 26

    var body: some View {
        TimelineView(.animation) { tl in
            Canvas { ctx, size in
                let elapsed = tl.date.timeIntervalSince(event.start)
                guard elapsed >= 0, elapsed <= lifetime else { return }
                let t      = CGFloat(elapsed)
                let life   = CGFloat(lifetime)
                let progress = t / life           // 0…1
                let easedOut = 1 - pow(1 - progress, 2.5)  // ease-out

                for i in 0..<particleCount {
                    let seed  = Double(i)
                    let phase = seed / Double(particleCount)
                    let angle = phase * 2 * .pi + seed * 0.13

                    // Per-particle reach varies — adds organic spread
                    let reach = CGFloat(220 + (seed.truncatingRemainder(dividingBy: 5)) * 22)
                    let r = reach * easedOut
                    let px = event.center.x + cos(angle) * r
                    let py = event.center.y + sin(angle) * r

                    let alpha = Double(1.0 - progress)
                    let pR    = CGFloat(7.0 * (1.0 - progress) + 2.0)
                    let color = accent

                    // Glow
                    let gR = pR * 3.0
                    ctx.fill(
                        Path(ellipseIn: CGRect(x: px - gR, y: py - gR, width: gR*2, height: gR*2)),
                        with: .radialGradient(
                            Gradient(colors: [color.opacity(alpha * 0.45), .clear]),
                            center: CGPoint(x: px, y: py),
                            startRadius: 0, endRadius: gR
                        )
                    )

                    // Core
                    ctx.fill(
                        Path(ellipseIn: CGRect(x: px - pR, y: py - pR, width: pR*2, height: pR*2)),
                        with: .radialGradient(
                            Gradient(stops: [
                                .init(color: Color.white.opacity(alpha), location: 0.0),
                                .init(color: color.opacity(alpha),       location: 0.5),
                                .init(color: color.opacity(0),           location: 1.0),
                            ]),
                            center: CGPoint(x: px, y: py),
                            startRadius: 0, endRadius: pR
                        )
                    )
                }

                // Central flash ring — bright at start, fades out fast
                if progress < 0.35 {
                    let ringR  = 24 + 80 * progress
                    let ringAlpha = (0.55 * (1 - progress / 0.35))
                    ctx.stroke(
                        Path(ellipseIn: CGRect(x: event.center.x - ringR,
                                                y: event.center.y - ringR,
                                                width: ringR*2, height: ringR*2)),
                        with: .color(Color.white.opacity(Double(ringAlpha))),
                        lineWidth: 2.5
                    )
                }
            }
        }
    }
}

// ---------------------------------------------------------------------------
// PitLandingView — one-shot reaction the moment the ball drops into a pit.
//
// The look is keyed to the equipped Pit so each cosmetic swallows the ball
// in character: water pits splash, fire pits throw embers, void pits implode
// inward, the nightclub pit bursts confetti, and everything else coughs up a
// soft dust poof.  Renders for ~0.6s after the event, then draws nothing.
// ---------------------------------------------------------------------------
struct PitLandingView: View {
    let event: PitLandingEvent
    private let lifetime: TimeInterval = 0.6

    /// Coarse reaction families — keeps the Canvas branching readable while
    /// every Pit maps to a deliberate feel.
    private enum Style { case splash, embers, smoke, voidImplosion, confetti }

    private var style: Style {
        switch event.pit {
        case .pond, .downpour, .syrup, .deepEnd:       return .splash
        case .vent:                                    return .splash   // Quality round: Abyssal Depths
        case .evil, .ember, .sunset, .dusk, .crater:   return .embers
        case .space, .eclipse, .aurora, .midnight,
             .twilight, .velvet:                       return .voidImplosion
        case .nightclub:                               return .confetti
        case .tidePool:                                return .splash
        case .reef:                                    return .splash   // Standard audit: Ocean
        default:                                       return .smoke
        }
    }

    /// Primary / secondary tints per pit, used by the splash & smoke styles
    /// (embers/void/confetti carry their own fixed palettes).
    private var tint: (Color, Color) {
        switch event.pit {
        case .pond:      return (Color(red: 0.55, green: 0.85, blue: 1.0),  Color(red: 0.18, green: 0.50, blue: 0.62))
        case .downpour:  return (Color(red: 0.62, green: 0.78, blue: 1.0),  Color(red: 0.10, green: 0.16, blue: 0.26))
        case .syrup:     return (Color(red: 0.55, green: 0.25, blue: 0.18), Color(red: 0.20, green: 0.06, blue: 0.10))
        case .meadow:    return (Color(red: 0.55, green: 0.78, blue: 0.42), Color(red: 0.10, green: 0.22, blue: 0.10))
        case .canyon:    return (Color(red: 0.78, green: 0.52, blue: 0.34), Color(red: 0.32, green: 0.14, blue: 0.08))
        case .graveyard: return (Color(red: 0.45, green: 0.55, blue: 0.45), Color(red: 0.10, green: 0.14, blue: 0.10))
        case .deepEnd:   return (Color(red: 0.50, green: 0.78, blue: 1.0),  Color(red: 0.06, green: 0.20, blue: 0.48))
        case .maelstrom: return (Color(red: 0.70, green: 0.72, blue: 0.78), Color(red: 0.30, green: 0.30, blue: 0.36))
        case .tidePool:  return (Color(red: 0.50, green: 0.90, blue: 0.86), Color(red: 0.06, green: 0.36, blue: 0.42))
        case .vault:     return (Color(red: 1.00, green: 0.86, blue: 0.42), Color(red: 0.46, green: 0.32, blue: 0.08))
        // — Quality round: Abyssal Depths —
        case .vent:      return (Color(red: 0.55, green: 0.92, blue: 0.95), Color(red: 0.05, green: 0.14, blue: 0.24))
        // — Standard audit: Ocean, Bloom —
        case .reef:      return (Color(red: 0.60, green: 0.88, blue: 0.96), Color(red: 0.04, green: 0.20, blue: 0.40))
        case .deepRose:  return (Color(red: 0.98, green: 0.62, blue: 0.74), Color(red: 0.46, green: 0.08, blue: 0.22))
        default:         return (Color(white: 0.78),                        Color(white: 0.42))
        }
    }

    var body: some View {
        TimelineView(.animation) { tl in
            Canvas { ctx, size in
                let elapsed = tl.date.timeIntervalSince(event.start)
                guard elapsed >= 0, elapsed <= lifetime else { return }
                let p = CGFloat(elapsed / lifetime)   // 0…1 progress
                let c = event.center
                // Seed from the event start so particle placement is stable
                // across this landing's frames but differs between falls.
                let seed = event.start.timeIntervalSinceReferenceDate.bitPattern ^ 0x9E37_79B9_7F4A_7C15
                var rng = SeededRNG(seed: seed)
                switch style {
                case .splash:        drawSplash(ctx, c, p, &rng)
                case .embers:        drawEmbers(ctx, c, p, &rng)
                case .smoke:         drawSmoke(ctx, c, p, &rng)
                case .voidImplosion: drawVoid(ctx, c, p, &rng)
                case .confetti:      drawConfetti(ctx, c, p, &rng)
                }
            }
        }
    }

    // MARK: Style renderers

    /// Water: an expanding ripple ring plus droplets that arc up then fall.
    private func drawSplash(_ ctx: GraphicsContext, _ c: CGPoint, _ p: CGFloat, _ rng: inout SeededRNG) {
        let (bright, deep) = tint
        // Ripple ring — expands and fades.
        let ringR = 10 + 70 * p
        ctx.stroke(
            Path(ellipseIn: CGRect(x: c.x - ringR, y: c.y - ringR, width: ringR * 2, height: ringR * 2)),
            with: .color(bright.opacity(Double(0.5 * (1 - p)))),
            lineWidth: 2.5 * (1 - p) + 0.5
        )
        // Droplets — launched outward+up, pulled back down by gravity.
        let drops = 11
        for i in 0..<drops {
            let ang = (Double(i) / Double(drops)) * .pi - .pi   // upper hemisphere
            let spread = 70 + rng.nextUnit() * 60
            let vx = CGFloat(cos(ang)) * CGFloat(spread)
            let vy = CGFloat(sin(ang)) * CGFloat(spread) * 1.2
            let gx = c.x + vx * p
            let gy = c.y + vy * p + 220 * p * p           // gravity arc
            let r  = CGFloat(2 + rng.nextUnit() * 3) * (1 - p * 0.6)
            ctx.fill(
                Path(ellipseIn: CGRect(x: gx - r, y: gy - r, width: r * 2, height: r * 2)),
                with: .color((i % 2 == 0 ? bright : deep).opacity(Double(1 - p)))
            )
        }
    }

    /// Fire: a quick warm flash then sparks shooting up and flickering out.
    private func drawEmbers(_ ctx: GraphicsContext, _ c: CGPoint, _ p: CGFloat, _ rng: inout SeededRNG) {
        // Warm flash, brightest at the start.
        if p < 0.4 {
            let fR = 22 + 60 * p
            ctx.fill(
                Path(ellipseIn: CGRect(x: c.x - fR, y: c.y - fR, width: fR * 2, height: fR * 2)),
                with: .radialGradient(
                    Gradient(colors: [Color(red: 1.0, green: 0.7, blue: 0.2).opacity(Double(0.6 * (1 - p / 0.4))), .clear]),
                    center: c, startRadius: 0, endRadius: fR
                )
            )
        }
        var lighter = ctx
        lighter.blendMode = .plusLighter
        let sparks = 16
        for i in 0..<sparks {
            let ang = -(.pi / 2) + (rng.nextUnit() - 0.5) * 2.4   // mostly upward
            let speed = 80 + rng.nextUnit() * 110
            let sx = c.x + CGFloat(cos(ang)) * CGFloat(speed) * p
            let sy = c.y + CGFloat(sin(ang)) * CGFloat(speed) * p + 60 * p * p
            let flick = 0.5 + 0.5 * sin(Double(i) * 1.7 + Double(p) * 18)
            let r = CGFloat(1.5 + rng.nextUnit() * 2.5) * (1 - p)
            let col = i % 3 == 0
                ? Color(red: 1.0, green: 0.9, blue: 0.4)
                : Color(red: 1.0, green: 0.45, blue: 0.1)
            lighter.fill(
                Path(ellipseIn: CGRect(x: sx - r, y: sy - r, width: r * 2, height: r * 2)),
                with: .color(col.opacity(Double((1 - p) * flick)))
            )
        }
    }

    /// Default: a few soft dust puffs that rise and expand as they fade.
    private func drawSmoke(_ ctx: GraphicsContext, _ c: CGPoint, _ p: CGFloat, _ rng: inout SeededRNG) {
        let (bright, deep) = tint
        let puffs = 6
        for i in 0..<puffs {
            let ang = (Double(i) / Double(puffs)) * 2 * .pi + rng.nextUnit()
            let dist = (18 + rng.nextUnit() * 22) * Double(p)
            let px = c.x + CGFloat(cos(ang)) * CGFloat(dist)
            let py = c.y + CGFloat(sin(ang)) * CGFloat(dist) - 40 * p   // drift up
            let r  = CGFloat(10 + rng.nextUnit() * 14) * (0.5 + p)      // grow
            ctx.fill(
                Path(ellipseIn: CGRect(x: px - r, y: py - r, width: r * 2, height: r * 2)),
                with: .radialGradient(
                    Gradient(colors: [
                        (i % 2 == 0 ? bright : deep).opacity(Double(0.40 * (1 - p))),
                        .clear,
                    ]),
                    center: CGPoint(x: px, y: py), startRadius: 0, endRadius: r
                )
            )
        }
    }

    /// Void: particles are pulled inward and snuffed out, with a faint dark
    /// shockwave ring — the pit "swallows" the ball.
    private func drawVoid(_ ctx: GraphicsContext, _ c: CGPoint, _ p: CGFloat, _ rng: inout SeededRNG) {
        var lighter = ctx
        lighter.blendMode = .plusLighter
        let motes = 18
        for _ in 0..<motes {
            let ang  = rng.nextUnit() * 2 * .pi
            let r0   = 30 + rng.nextUnit() * 55
            let r    = CGFloat(r0) * (1 - p)               // collapse inward
            let mx   = c.x + CGFloat(cos(ang)) * r
            let my   = c.y + CGFloat(sin(ang)) * r
            let dot  = CGFloat(1.0 + rng.nextUnit() * 1.8) * (1 - p * 0.4)
            lighter.fill(
                Path(ellipseIn: CGRect(x: mx - dot, y: my - dot, width: dot * 2, height: dot * 2)),
                with: .color(Color(red: 0.75, green: 0.82, blue: 1.0).opacity(Double(0.85 * (1 - p))))
            )
        }
        // Dark imploding shockwave ring.
        let ringR = 60 * (1 - p) + 6
        ctx.stroke(
            Path(ellipseIn: CGRect(x: c.x - ringR, y: c.y - ringR, width: ringR * 2, height: ringR * 2)),
            with: .color(Color(red: 0.55, green: 0.45, blue: 0.95).opacity(Double(0.5 * (1 - p)))),
            lineWidth: 2.0
        )
    }

    /// Nightclub: a quick burst of multicoloured confetti dots that fall.
    private func drawConfetti(_ ctx: GraphicsContext, _ c: CGPoint, _ p: CGFloat, _ rng: inout SeededRNG) {
        let cols = [Color(red: 1.0, green: 0.20, blue: 0.70),
                    Color(red: 0.30, green: 0.80, blue: 1.0),
                    Color(red: 1.0, green: 0.85, blue: 0.20),
                    Color(red: 0.60, green: 0.30, blue: 1.0)]
        let bits = 18
        for i in 0..<bits {
            let ang = rng.nextUnit() * 2 * .pi
            let speed = 70 + rng.nextUnit() * 90
            let bx = c.x + CGFloat(cos(ang)) * CGFloat(speed) * p
            let by = c.y + CGFloat(sin(ang)) * CGFloat(speed) * p + 200 * p * p
            let s  = CGFloat(3 + rng.nextUnit() * 3) * (1 - p * 0.5)
            ctx.fill(
                Path(CGRect(x: bx - s / 2, y: by - s / 2, width: s, height: s * 1.6)),
                with: .color(cols[i % cols.count].opacity(Double(1 - p)))
            )
        }
    }
}

// ---------------------------------------------------------------------------
// BankedCoinView — an already-collected coin in a level: the shared punched
// coin, gray and faded, so it reads as "already yours" (it was a plain gray
// disc with no triangle).
// ---------------------------------------------------------------------------
struct BankedCoinView: View {
    let size: CGFloat
    var body: some View {
        CoinFace(size: size)
            .saturation(0)
            .opacity(0.45)
    }
}

// ---------------------------------------------------------------------------
// ToolbarCoinIcon — the shared coin for use INSIDE a navigation toolbar.
// iOS draws toolbar content as a single tinted color, which turned the coin
// into a plain disc with no triangle.  This draws the same CoinFace into a
// full-color image once per size and shows it with its original colors.
// ---------------------------------------------------------------------------
struct ToolbarCoinIcon: View {
    let size: CGFloat

    var body: some View {
        if let image = Self.image(size: size) {
            Image(uiImage: image)
                .renderingMode(.original)
                .resizable()
                .frame(width: size, height: size)
                .accessibilityHidden(true)
        } else {
            CoinIcon(size: size)
        }
    }

    @MainActor private static var cache: [CGFloat: UIImage] = [:]

    @MainActor static func image(size: CGFloat) -> UIImage? {
        if let cached = cache[size] { return cached }
        let renderer = ImageRenderer(content: CoinFace(size: size))
        renderer.scale = 3
        let image = renderer.uiImage?.withRenderingMode(.alwaysOriginal)
        cache[size] = image
        return image
    }
}

// ---------------------------------------------------------------------------
// SpinningCoinView — the in-level coin.  The same flat punched coin as
// CoinIcon (design C: flat gold disc, dark outline, one bold dark triangle),
// spinning: the face is squashed horizontally by |sin(t)|.  Behind it sits a
// thin outline-colored sliver, so at the edge-on moment the coin shows as a
// thin dark line instead of vanishing.  No gradients, highlights or shading.
// With Reduce Motion the coin stays still, face-on.
//
// Phased per coin so adjacent coins never go edge-on at the same time.
// ---------------------------------------------------------------------------
struct SpinningCoinView: View {
    let size:  CGFloat
    let phase: Double

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if reduceMotion {
            CoinFace(size: size)
                .frame(width: size, height: size)
        } else {
            TimelineView(.animation) { tl in
                let t       = tl.date.timeIntervalSinceReferenceDate
                let spinRaw = abs(sin(t * 2.6 + phase))
                let bob     = sin(t * 2.2 + phase * 0.7) * 1.6

                coinBody(spinRaw: spinRaw)
                    .offset(y: bob)
            }
        }
    }

    private func coinBody(spinRaw: Double) -> some View {
        ZStack {
            // Edge-on sliver: the coin's thickness as one flat dark line.
            Capsule()
                .fill(CoinIcon.outlineColor)
                .frame(width: CoinFace.outlineWidth(for: size), height: size * 0.96)

            // The face, squashed by the spin.
            CoinFace(size: size)
                .frame(width: size, height: size)
                .scaleEffect(x: CGFloat(spinRaw), y: 1.0)
        }
        .frame(width: size, height: size)
    }
}

// ---------------------------------------------------------------------------
// CoinIcon — the single source of truth for what a Roll Along coin
// looks like everywhere outside the gameplay arena (home page lives /
// coin pill, level-clear summary, level-select stats, cosmetic shop
// header + per-item price, buy-lives/buy-coins sheets).  The in-game
// spinning coin (SpinningCoinView) draws the same face, squashed by its spin.
//
// Design C, the punched coin (chosen 2026-11-17): a flat gold disc, a dark
// outline and one bold dark triangle — see CoinFace for the proportions.
// ---------------------------------------------------------------------------
/// A wavy ring traced near the coin's outer edge — the "squiggle" engraving
/// shared by every coin (static icon + in-game spinning coin).
struct CoinSquiggle: Shape {
    var waves: Int = 28
    func path(in rect: CGRect) -> Path {
        var p = Path()
        let c = CGPoint(x: rect.midX, y: rect.midY)
        let dim = min(rect.width, rect.height)
        let baseR = dim * 0.405
        let amp = dim * 0.022
        let steps = 220
        for i in 0...steps {
            let ang = Double(i) / Double(steps) * 2 * .pi
            let r = baseR + CGFloat(sin(ang * Double(waves))) * amp
            let pt = CGPoint(x: c.x + CGFloat(cos(ang)) * r,
                             y: c.y + CGFloat(sin(ang)) * r)
            if i == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
        }
        p.closeSubpath()
        return p
    }
}

/// An equilateral triangle (point up) — the "hole" punched in the coin's centre.
struct CoinTriangle: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        let c = CGPoint(x: rect.midX, y: rect.midY)
        let r = min(rect.width, rect.height) * 0.5
        for i in 0..<3 {
            let a = -Double.pi / 2 + Double(i) * (2 * .pi / 3)
            let pt = CGPoint(x: c.x + CGFloat(cos(a)) * r,
                             y: c.y + CGFloat(sin(a)) * r)
            if i == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
        }
        p.closeSubpath()
        return p
    }
}

/// Design C, the punched coin: a flat disc with a dark outline and one bold
/// dark triangle (point up) in the middle.  No gradients, highlights or
/// shadows.  Proportions (of the coin's diameter `size`):
///   • outline width 8%, but never thinner than 1 pt;
///   • triangle: circumradius 25%, centered 3% below the middle, corners
///     rounded; its frame is never under 4 pt (a side of about 3.5 pt), so it
///     stays legible on the 9–12 pt coins in the purchase-sheet piles.
/// Used by CoinIcon (everywhere outside play) and SpinningCoinView (in play).
struct CoinFace: View {
    let size: CGFloat
    var platinum: Bool = false

    /// Outline width for a coin of this diameter (8%, at least 1 pt).
    static func outlineWidth(for size: CGFloat) -> CGFloat { max(1, size * 0.08) }

    var body: some View {
        let face = platinum ? CoinIcon.platinumFaceColor : CoinIcon.faceColor
        let mark = platinum ? CoinIcon.platinumOutlineColor : CoinIcon.outlineColor
        let outline = Self.outlineWidth(for: size)
        // Triangle frame = 2 × circumradius (CoinTriangle fills to half the
        // frame); 0.50 × size gives the design's 25% circumradius.
        let tri = max(size * 0.50, 4.0)
        let corner = max(size * 0.04, 0.8)
        return ZStack {
            Circle().fill(mark)
            Circle().fill(face).padding(outline)
            CoinTriangle()
                .fill(mark)
                .overlay(CoinTriangle().stroke(mark, style: StrokeStyle(lineWidth: corner, lineJoin: .round)))
                .frame(width: tri, height: tri)
                .offset(y: size * 0.03)
        }
        .frame(width: size, height: size)
    }
}

struct CoinIcon: View {
    let size: CGFloat
    let platinum: Bool

    init(size: CGFloat = 18, platinum: Bool = false) {
        self.size = size
        self.platinum = platinum
    }

    var body: some View {
        CoinFace(size: size, platinum: platinum)
    }

    // Design C colors.  Gold face #F5B82E, outline and mark #8A5A0E.
    static let faceColor    = Color(red: 0xF5 / 255.0, green: 0xB8 / 255.0, blue: 0x2E / 255.0)
    static let outlineColor = Color(red: 0x8A / 255.0, green: 0x5A / 255.0, blue: 0x0E / 255.0)
    // Platinum bonus coin (Smash and Grab): the same flat shape in cool
    // silver.  Face #D9E2EE, outline and mark #5A6B82.
    static let platinumFaceColor    = Color(red: 0xD9 / 255.0, green: 0xE2 / 255.0, blue: 0xEE / 255.0)
    static let platinumOutlineColor = Color(red: 0x5A / 255.0, green: 0x6B / 255.0, blue: 0x82 / 255.0)

    // Gradients kept for the purchase-sheet decorations that use them (the
    // "$" on the coin sack, the hoard ring).  Coins themselves are flat.
    static let goldenFace = LinearGradient(
        stops: [
            .init(color: Color(red: 1.00, green: 0.94, blue: 0.55), location: 0.00),
            .init(color: Color(red: 0.97, green: 0.79, blue: 0.22), location: 0.45),
            .init(color: Color(red: 0.78, green: 0.50, blue: 0.06), location: 1.00),
        ],
        startPoint: .top, endPoint: .bottom
    )
    static let goldenFaceDeep = LinearGradient(
        stops: [
            .init(color: Color(red: 0.85, green: 0.70, blue: 0.18), location: 0.00),
            .init(color: Color(red: 0.72, green: 0.50, blue: 0.10), location: 1.00),
        ],
        startPoint: .top, endPoint: .bottom
    )

    // Platinum variant — a cool silver face for the 3-point bonus coin.
    static let platinumFace = LinearGradient(
        stops: [
            .init(color: Color(red: 0.93, green: 0.96, blue: 1.00), location: 0.00),
            .init(color: Color(red: 0.74, green: 0.81, blue: 0.90), location: 0.45),
            .init(color: Color(red: 0.47, green: 0.55, blue: 0.66), location: 1.00),
        ],
        startPoint: .top, endPoint: .bottom
    )
    static let platinumFaceDeep = LinearGradient(
        stops: [
            .init(color: Color(red: 0.80, green: 0.86, blue: 0.94), location: 0.00),
            .init(color: Color(red: 0.55, green: 0.63, blue: 0.74), location: 1.00),
        ],
        startPoint: .top, endPoint: .bottom
    )
}

// ---------------------------------------------------------------------------
// AudioManager — game sound layer.
//
// Rules (so Roll Along never changes how other apps' audio sounds):
//   • ONE audio session setup, at launch: category .ambient, mode .default,
//     no options beyond mixing.  Ambient mixes with Spotify & co. at full
//     volume (no ducking, no pausing), respects the ring/silent switch, and
//     never touches the microphone, so the route never drops to a headset
//     (Bluetooth HFP) profile.  No preferred sample rate or buffer size is
//     ever set — the hardware keeps whatever the music app chose.
//   • The session is activated once and only re-activated after the system
//     deactivates it (interruption ended, engine stopped) — never per sound.
//   • Every game sound plays through one AVAudioEngine at a modest level with
//     headroom.  The old bounce/coin/fanfare used full-scale system sounds
//     (AudioServicesPlaySystemSound), which summed with loud music can push
//     the iPhone speaker's protection limiter into compressing the whole mix
//     — heard as muffled, crunchy music for as long as the sound plays.
//
// There is intentionally no "drop" sound.  When the ball falls, we lean
// entirely on a double-tap haptic.
// ---------------------------------------------------------------------------
final class AudioManager {
    static let shared = AudioManager()

    private let engine = AVAudioEngine()
    private let winPlayer = AVAudioPlayerNode()
    private let uiPlayer = AVAudioPlayerNode()
    private let fanfarePlayer = AVAudioPlayerNode()
    private var winBuffer: AVAudioPCMBuffer?
    private var bounceBuffer: AVAudioPCMBuffer?
    private var coinBuffer: AVAudioPCMBuffer?
    private var fanfareBuffer: AVAudioPCMBuffer?
    private var sessionConfigured = false
    private var observersInstalled = false
    /// Overall level of game sounds.  Leaves headroom so a game sound mixed
    /// on top of loud music never clips the output.
    private static let masterVolume: Float = 0.55
    /// Every audio-session and engine call runs on this queue, never on the
    /// main thread: activating the session can block for a moment.
    private let audioQueue = DispatchQueue(label: "rollalong.audio", qos: .userInitiated)

    private init() {}

    /// Set the session category once, as early as possible (app launch), so
    /// nothing — a muted clip, an ad, a first sound — ever runs under the
    /// default .soloAmbient category, which would stop other apps' audio.
    /// Setting the category does not activate the session or start audio.
    func configureSessionAtLaunch() {
        audioQueue.async {
            try? AVAudioSession.sharedInstance().setCategory(.ambient, mode: .default, options: [])
        }
    }

    /// Activate the session once and build the engine + sound buffers.
    func prepareIfNeeded() {
        guard !sessionConfigured else { return }
        sessionConfigured = true

        audioQueue.async { [self] in
            let session = AVAudioSession.sharedInstance()
            try? session.setCategory(.ambient, mode: .default, options: [])
            try? session.setActive(true)

            for p in [winPlayer, uiPlayer, fanfarePlayer] { engine.attach(p) }
            let format = engine.outputNode.outputFormat(forBus: 0)
            for p in [winPlayer, uiPlayer, fanfarePlayer] {
                engine.connect(p, to: engine.mainMixerNode, format: format)
            }
            engine.mainMixerNode.outputVolume = Self.masterVolume
            winBuffer     = makeWinBuffer(format: format)
            bounceBuffer  = makeTone(format: format, notes: [(0, 1760, 0.035, 0.18)], length: 0.09)
            coinBuffer    = makeTone(format: format, notes: [(0, 1318.5, 0.05, 0.16),
                                                             (0.045, 1975.5, 0.07, 0.16)], length: 0.16)
            fanfareBuffer = makeTone(format: format, notes: [(0.00, 784.0, 0.20, 0.14),
                                                             (0.10, 987.8, 0.20, 0.14),
                                                             (0.20, 1174.7, 0.25, 0.15),
                                                             (0.32, 1568.0, 0.45, 0.17)], length: 1.1)
            engine.prepare()
            try? engine.start()
        }

        guard !observersInstalled else { return }
        observersInstalled = true
        // The system stops the engine on an interruption (call, Siri, alarm)
        // or a route change (AirPods in/out).  Restart it then — re-activating
        // the session only when the engine actually stopped.
        let nc = NotificationCenter.default
        nc.addObserver(forName: AVAudioSession.interruptionNotification,
                       object: nil, queue: .main) { [weak self] note in
            guard let self,
                  let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  AVAudioSession.InterruptionType(rawValue: raw) == .ended else { return }
            self.restartEngineIfStopped()
        }
        nc.addObserver(forName: .AVAudioEngineConfigurationChange,
                       object: engine, queue: .main) { [weak self] _ in
            self?.restartEngineIfStopped()
        }
        nc.addObserver(forName: UIApplication.didBecomeActiveNotification,
                       object: nil, queue: .main) { [weak self] _ in
            self?.restartEngineIfStopped()
        }
    }

    /// Restart the engine only if the system stopped it; otherwise do nothing
    /// (no session re-activation on every foreground).
    private func restartEngineIfStopped() {
        audioQueue.async { [self] in
            guard sessionConfigured, !engine.isRunning else { return }
            try? AVAudioSession.sharedInstance().setActive(true)
            engine.prepare()
            try? engine.start()
        }
    }

    private func play(_ buffer: AVAudioPCMBuffer?, on player: AVAudioPlayerNode) {
        audioQueue.async { [self] in
            guard let buffer else { return }
            // Only play when the engine is already rendering.  Playing on a
            // just-started engine that hasn't seen an IO cycle crashes; a rare
            // skipped sound is the safe trade.
            guard engine.isRunning else {
                restartEngineIfStopped()
                return
            }
            player.scheduleBuffer(buffer, at: nil, options: .interrupts, completionHandler: nil)
            if !player.isPlaying { player.play() }
        }
    }

    func playWin(enabled: Bool) {
        guard enabled else { return }
        prepareIfNeeded()
        play(winBuffer, on: winPlayer)
    }

    /// Short soft tick for wall bounces.
    func playBounce(enabled: Bool) {
        guard enabled else { return }
        prepareIfNeeded()
        play(bounceBuffer, on: uiPlayer)
    }

    /// Two-note coin pickup blip.
    func playCoin(enabled: Bool) {
        guard enabled else { return }
        prepareIfNeeded()
        play(coinBuffer, on: uiPlayer)
    }

    /// The Platinum-capstone fanfare: the win arpeggio plus a brighter rising
    /// flourish on its own channel, so the once-ever moment sounds grander.
    func playCapstoneFanfare(enabled: Bool) {
        guard enabled else { return }
        prepareIfNeeded()
        play(winBuffer, on: winPlayer)
        play(fanfareBuffer, on: fanfarePlayer)
    }

    /// Simple synthesized tones: each note = (start s, Hz, decay s, gain).
    private func makeTone(format: AVAudioFormat,
                          notes: [(start: Double, freq: Double, decay: Double, gain: Double)],
                          length: Double) -> AVAudioPCMBuffer? {
        let sampleRate: Double = format.sampleRate
        let frameCount = AVAudioFrameCount(sampleRate * length)
        guard frameCount > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount),
              let channelData = buffer.floatChannelData else { return nil }
        buffer.frameLength = frameCount
        let channelCount = Int(format.channelCount)
        let attack: Double = 0.004
        for frame in 0..<Int(frameCount) {
            let t: Double = Double(frame) / sampleRate
            var s: Double = 0
            for n in notes where t >= n.start {
                let local: Double = t - n.start
                let env: Double = local < attack ? local / attack : exp(-(local - attack) / n.decay)
                s += sin(2.0 * .pi * n.freq * local) * env * n.gain
            }
            let sample = Float(max(-0.6, min(0.6, s)))
            for ch in 0..<channelCount { channelData[ch][frame] = sample }
        }
        return buffer
    }

    // MARK: - Win sound synthesis

    /// Synthesises a short C-major arpeggio (C5 → E5 → G5 → C6) with a
    /// gentle exponential decay on each note.  Sounds bright and celebratory
    /// without being loud or jangly.  Total ~0.7s.
    private func makeWinBuffer(format: AVAudioFormat) -> AVAudioPCMBuffer? {
        let sampleRate = format.sampleRate
        let totalDuration = 0.75
        let frameCount = AVAudioFrameCount(sampleRate * totalDuration)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) else {
            return nil
        }
        buffer.frameLength = frameCount

        // Notes: (startSec, attackEndSec, releaseDuration, freqHz, gain)
        let notes: [(start: Double, attack: Double, release: Double, freq: Double, gain: Double)] = [
            (0.00, 0.012, 0.32, 523.25, 0.20),   // C5
            (0.08, 0.012, 0.32, 659.25, 0.20),   // E5
            (0.16, 0.012, 0.34, 783.99, 0.22),   // G5
            (0.26, 0.018, 0.45, 1046.50, 0.26),  // C6  — slightly louder finale
        ]

        guard let channelData = buffer.floatChannelData else { return nil }
        let channelCount = Int(format.channelCount)

        for frame in 0..<Int(frameCount) {
            let t = Double(frame) / sampleRate
            var s: Double = 0
            for n in notes {
                guard t >= n.start else { continue }
                let local = t - n.start
                // Attack ramp then exponential release.
                let envelope: Double
                if local < n.attack {
                    envelope = local / n.attack
                } else {
                    let decay = local - n.attack
                    envelope = exp(-decay / n.release)
                }
                // Tiny bit of second harmonic for warmth.
                let fundamental = sin(2.0 * .pi * n.freq * local)
                let harmonic    = sin(2.0 * .pi * n.freq * 2.0 * local) * 0.18
                s += (fundamental + harmonic) * envelope * n.gain
            }
            // Clamp with headroom.
            let sample = Float(max(-0.6, min(0.6, s)))
            for ch in 0..<channelCount {
                channelData[ch][frame] = sample
            }
        }
        return buffer
    }
}

// ---------------------------------------------------------------------------
// TutorialConfettiBurst — a short, one-time confetti burst for the starter-set
// picker.  Pieces shoot up from behind the card and fall away; everything is
// gone by ~1.8 s and the timeline then pauses.  Never shown with Reduce
// Motion (the caller checks).
// ---------------------------------------------------------------------------
private struct TutorialConfettiBurst: View {
    let start: Date
    private static let duration: Double = 1.8
    private static let pieces = 70
    private static let colors: [Color] = [
        Color(red: 1.00, green: 0.82, blue: 0.30), Color(red: 0.36, green: 0.85, blue: 0.55),
        Color(red: 0.35, green: 0.65, blue: 1.00), Color(red: 1.00, green: 0.40, blue: 0.40),
        Color(red: 0.75, green: 0.55, blue: 1.00), Color.white
    ]

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60.0,
                                paused: Date().timeIntervalSince(start) > Self.duration)) { tl in
            Canvas { ctx, size in
                let t: Double = tl.date.timeIntervalSince(start)
                guard t >= 0, t < Self.duration else { return }
                let fade: Double = t < Self.duration - 0.5 ? 1 : max(0, (Self.duration - t) / 0.5)
                let w: Double = Double(size.width)
                let h: Double = Double(size.height)
                for i in 0..<Self.pieces {
                    let seed: Double = Double(i) * 0.6180339887
                    let frac: Double = seed.truncatingRemainder(dividingBy: 1)
                    let angle: Double = (-0.5 - 0.42 + 0.84 * frac) * Double.pi   // upward fan
                    let speed: Double = 520 + 380 * Double((i * 37) % 100) / 100
                    let x: Double = w / 2 + cos(angle) * speed * t
                    let y: Double = h * 0.62 + sin(angle) * speed * t + 450 * t * t
                    let rot: Double = t * (4 + 6 * frac) + seed * 6.28
                    var piece = Path(roundedRect: CGRect(x: -4, y: -6, width: 8, height: 12),
                                     cornerRadius: 2)
                    piece = piece.applying(CGAffineTransform(rotationAngle: rot)
                        .concatenating(CGAffineTransform(translationX: x, y: y)))
                    let color: Color = Self.colors[i % Self.colors.count]
                    ctx.fill(piece, with: .color(color.opacity(0.95 * fade)))
                }
            }
        }
    }
}
