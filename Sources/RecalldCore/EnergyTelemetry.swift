import Foundation
import Synchronization

/// Independent runtime switches for Stage 2 energy optimizations.
/// Every switch defaults to its production setting and can be overridden via
/// environment variables (`RECALLD_ENERGY_*=0|1`) or in-process test overrides
/// so each optimization can be A/B-tested or rolled back independently.
public struct EnergySwitches: Sendable, Equatable {
    /// I2: Verified PID-to-bundle identity cache with late `isTerminated` checks.
    public var processLookupCache: Bool
    /// I3: Skip EventKit queries while the menu popover is closed and reuse fresh coordinator disk capacity.
    public var closedMenuOptimization: Bool
    /// I4: Prefer a warm idle Hebrew OCR worker instead of round-robin cold-loading extra lanes.
    public var warmHebrewWorker: Bool
    /// Enable the optional, pinned Accelerate word reader for in-memory live frames.
    public var liveCTC: Bool
    /// Reuse exact live Vision results and verified unchanged word regions.
    public var liveVisionReuse: Bool
    /// G1 (Amendment A1): Per-window blank-title resolution cache with 60 s reconciliation and auto-fallback.
    public var blankWindowCache: Bool
    /// G1 shadow verification mode: run SCK even on cache hits and count matches/mismatches.
    public var blankWindowShadow: Bool
    /// G2: Selective NV12 two-plane locality bound before full RGB conversion.
    public var selectiveNV12Locality: Bool
    /// G2 shadow verification mode: run full RGB alongside the locality proof and count matches/mismatches.
    public var selectiveNV12Shadow: Bool

    public init(
        processLookupCache: Bool = true,
        closedMenuOptimization: Bool = true,
        warmHebrewWorker: Bool = true,
        liveCTC: Bool = true,
        liveVisionReuse: Bool = true,
        blankWindowCache: Bool = true,
        blankWindowShadow: Bool = false,
        selectiveNV12Locality: Bool = true,
        selectiveNV12Shadow: Bool = false
    ) {
        self.processLookupCache = processLookupCache
        self.closedMenuOptimization = closedMenuOptimization
        self.warmHebrewWorker = warmHebrewWorker
        self.liveCTC = liveCTC
        self.liveVisionReuse = liveVisionReuse
        self.blankWindowCache = blankWindowCache
        self.blankWindowShadow = blankWindowShadow
        self.selectiveNV12Locality = selectiveNV12Locality
        self.selectiveNV12Shadow = selectiveNV12Shadow
    }

    public static func fromEnvironment(_ env: [String: String] = ProcessInfo.processInfo.environment) -> Self {
        func flag(_ key: String, default fallback: Bool) -> Bool {
            guard let raw = env[key]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !raw.isEmpty else {
                return fallback
            }
            switch raw {
            case "1", "true", "yes", "on": return true
            case "0", "false", "no", "off": return false
            default: return fallback
            }
        }
        return Self(
            processLookupCache: flag("RECALLD_ENERGY_I2", default: true),
            closedMenuOptimization: flag("RECALLD_ENERGY_I3", default: true),
            warmHebrewWorker: flag("RECALLD_ENERGY_I4", default: true),
            liveCTC: flag("RECALLD_ENERGY_LIVE_CTC", default: true),
            liveVisionReuse: flag("RECALLD_ENERGY_LIVE_VISION", default: true),
            blankWindowCache: flag("RECALLD_ENERGY_G1", default: true),
            blankWindowShadow: flag("RECALLD_ENERGY_G1_SHADOW", default: false),
            selectiveNV12Locality: flag("RECALLD_ENERGY_G2", default: true),
            selectiveNV12Shadow: flag("RECALLD_ENERGY_G2_SHADOW", default: false)
        )
    }

    private static let overrideState = Mutex<EnergySwitches?>(nil)
    private static let envDefault = fromEnvironment()

    public static var current: EnergySwitches {
        overrideState.withLock { $0 } ?? envDefault
    }

    /// Replaces active switches for deterministic tests or A/B harnesses. Pass `nil` to restore environment defaults.
    public static func setOverride(_ value: EnergySwitches?) {
        overrideState.withLock { $0 = value }
    }
}

/// Bounded integer-only operational counters for energy gating and duty attribution.
/// Never stores titles, identifiers, captured text, pixel hashes, or audio data.
public final class EnergyCounters: Sendable {
    public struct Snapshot: Sendable, Equatable {
        // I2: Process identity cache
        public var processCacheHits: Int64 = 0
        public var processCacheMisses: Int64 = 0
        public var processCacheInvalidations: Int64 = 0

        // I3: Closed-menu health & shared capacity
        public var closedMenuHealthRefreshes: Int64 = 0
        public var openMenuHealthRefreshes: Int64 = 0
        public var menuDiskReads: Int64 = 0
        public var menuDiskReuses: Int64 = 0

        // I4: Warm Hebrew OCR worker pool
        public var hebrewWarmReuses: Int64 = 0
        public var hebrewColdSpills: Int64 = 0
        public var hebrewWorkerLoads: Int64 = 0
        public var liveCTCLoads: Int64 = 0
        public var liveCTCBatches: Int64 = 0
        public var liveCTCFallbacks: Int64 = 0
        public var stockCTCBatches: Int64 = 0
        public var liveVisionExact: Int64 = 0
        public var liveBilingualExact: Int64 = 0
        public var liveVisionRows: Int64 = 0

        // G1 (A1): General background meeting discovery & dedicated in-call scans
        public var meetingPollTotal: Int64 = 0
        public var meetingPollSkippedNoApps: Int64 = 0
        public var meetingPollSkippedCG: Int64 = 0
        public var meetingPollSkippedBlankCache: Int64 = 0
        public var meetingPollSCKScans: Int64 = 0
        public var meetingPollReconciliations: Int64 = 0
        public var meetingPollAutoFallbacks: Int64 = 0
        public var meetingPollShadowMatches: Int64 = 0
        public var meetingPollShadowMismatches: Int64 = 0
        public var inCallSCKScans: Int64 = 0

        // G2: Selective NV12 two-plane locality bound
        public var nv12TicksTotal: Int64 = 0
        public var nv12ExactSkips: Int64 = 0
        public var nv12LocalityAttempts: Int64 = 0
        public var nv12LocalityProven3: Int64 = 0
        public var nv12LocalityProven9: Int64 = 0
        public var nv12LocalityFallbacks: Int64 = 0
        public var nv12ShadowMatches: Int64 = 0
        public var nv12ShadowMismatches: Int64 = 0

        // v0.1.5 duty ranking: ASR loads/releases and AX reads
        public var asrEnglishLoads: Int64 = 0
        public var asrHebrewLoads: Int64 = 0
        public var asrReleaseQueueDrain: Int64 = 0
        public var asrReleaseOppositeLanguage: Int64 = 0
        public var axBrowserReads: Int64 = 0
        public var axNonBrowserReads: Int64 = 0

        public init() {}

        public var dictionary: [String: Int64] {
            [
                "process_cache_hits": processCacheHits,
                "process_cache_misses": processCacheMisses,
                "process_cache_invalidations": processCacheInvalidations,
                "closed_menu_health_refreshes": closedMenuHealthRefreshes,
                "open_menu_health_refreshes": openMenuHealthRefreshes,
                "menu_disk_reads": menuDiskReads,
                "menu_disk_reuses": menuDiskReuses,
                "hebrew_warm_reuses": hebrewWarmReuses,
                "hebrew_cold_spills": hebrewColdSpills,
                "hebrew_worker_loads": hebrewWorkerLoads,
                "live_ctc_loads": liveCTCLoads,
                "live_ctc_batches": liveCTCBatches,
                "live_ctc_fallbacks": liveCTCFallbacks,
                "stock_ctc_batches": stockCTCBatches,
                "live_vision_exact": liveVisionExact,
                "live_bilingual_exact": liveBilingualExact,
                "live_vision_rows": liveVisionRows,
                "meeting_poll_total": meetingPollTotal,
                "meeting_poll_skipped_no_apps": meetingPollSkippedNoApps,
                "meeting_poll_skipped_cg": meetingPollSkippedCG,
                "meeting_poll_skipped_blank_cache": meetingPollSkippedBlankCache,
                "meeting_poll_sck_scans": meetingPollSCKScans,
                "meeting_poll_reconciliations": meetingPollReconciliations,
                "meeting_poll_auto_fallbacks": meetingPollAutoFallbacks,
                "meeting_poll_shadow_matches": meetingPollShadowMatches,
                "meeting_poll_shadow_mismatches": meetingPollShadowMismatches,
                "in_call_sck_scans": inCallSCKScans,
                "nv12_ticks_total": nv12TicksTotal,
                "nv12_exact_skips": nv12ExactSkips,
                "nv12_locality_attempts": nv12LocalityAttempts,
                "nv12_locality_proven_3": nv12LocalityProven3,
                "nv12_locality_proven_9": nv12LocalityProven9,
                "nv12_locality_fallbacks": nv12LocalityFallbacks,
                "nv12_shadow_matches": nv12ShadowMatches,
                "nv12_shadow_mismatches": nv12ShadowMismatches,
                "asr_english_loads": asrEnglishLoads,
                "asr_hebrew_loads": asrHebrewLoads,
                "asr_release_queue_drain": asrReleaseQueueDrain,
                "asr_release_opposite_language": asrReleaseOppositeLanguage,
                "ax_browser_reads": axBrowserReads,
                "ax_non_browser_reads": axNonBrowserReads,
            ]
        }
    }

    public static let shared = EnergyCounters()

    private let state = Mutex(Snapshot())

    public init() {}

    public func increment(_ keyPath: WritableKeyPath<Snapshot, Int64>, by delta: Int64 = 1) {
        state.withLock { $0[keyPath: keyPath] &+= delta }
    }

    public func snapshot() -> Snapshot {
        state.withLock { $0 }
    }

    public func reset() {
        state.withLock { $0 = Snapshot() }
    }
}
