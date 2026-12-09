// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: 2026 ugfugl.io

//
//  AudioDecoder+CushionMemory.swift
//
//  The cushion LOSS FLOOR + per-host memory - the decay-limit-cycle fix.
//
//  MEASURED FAULT (extended wifi testing): the 60s-quiet decay stepped the
//  target down INTO the link's ambient loss floor, under-ran, re-ratcheted -
//  an audible blip every ~90s of clean play, the under-runs landing at targets
//  the ladder had just walked down from the link's ~80ms equilibrium. A slow
//  limit cycle: the exact disguised-oscillation the decay was meant to avoid,
//  one octave down. Plus several startup blips per session on both links while
//  the ratchet re-derived what the previous session already knew.
//
//  THREE LAYERS, all evidence-keyed, all recovering (no permanent give-ups):
//   (1) NEAR-MISS GATE - a decay step requires the quiet window's MIN fill to
//       have stayed a full step above empty. A trough that came within one
//       step of empty is the same starvation evidence as an under-run, minus
//       the audible event - it holds depth WITHOUT the user paying a blip.
//   (2) LOSS FLOOR - an EWMA of the target at each under-run learns the level
//       this link actually fails at; the decay never steps below floor + one
//       step without the floor itself decaying first. JITTERY-LINK ARGUMENT:
//       the floor adapts BOTH ways - fresh under-runs pull it up immediately
//       (evidence-weighted), and a slow ~10min quiet clock walks it down, so
//       a genuinely improved link re-earns shallow cushions while a link that
//       keeps proving its losses keeps its depth. Even a floor learned at the
//       cap self-heals: each 10min clean window lowers it a step, unblocking
//       the target decay - blocked states always have a clock running.
//   (3) PER-HOST MEMORY - the learned target + floor persist in UserDefaults
//       keyed "host|link" and SEED the
//       next session, so the cold pre-roll builds the depth this host+link
//       needs instead of re-paying the first-minutes ratchet walk. The link
//       is usually unknown at audio bring-up (the route probe feeds ~1-2s
//       later), so the seed starts from the best available record and a
//       one-shot resolve re-keys it when the route lands; if it never lands
//       (telemetry off), learning continues under the init key - the
//       "host|unknown" bucket converges by the same machinery, just unsplit.
//
//  Decay ABOVE the floor is untouched: transient distress spikes still come
//  back down at the same ~10ms/min. Zero host changes; everything here is
//  client-side playout depth policy.
//
//  ITS SIBLING (it guards the same cushion): the DRIFT-TRACKING RESAMPLER - the
//  deterministic clock-skew repayment, plus its per-device skew memory. It used to
//  live here; it now has its own file, AudioDecoder+Resampler.swift, which
//  carries the measured fault and the jittery-link argument.
//

import Foundation

extension AudioDecoder {

    // MARK: - Tunables

    /// Quiet window (ns) with ZERO under-runs required per one-step DECAY of the
    /// adaptive cushion back toward the base. Deliberately asymmetric against the
    /// grow path (grow: one step per real under-run; decay: ~60 clean seconds per
    /// step) so the target can't oscillate on a jittery link - recurring gaps hold
    /// the depth, while a genuinely calm link walks back down at ~10ms/min.
    /// The step is additionally gated on the window's MIN fill (near-miss
    /// evidence) and on the learned loss floor - the measured 90s decay→
    /// under-run→re-ratchet limit cycle this file exists to kill.
    static let playoutDecayQuietNanos: UInt64 = 60_000_000_000
    /// EWMA weight pulling the loss floor toward the target that just FAILED.
    /// 0.5 converges in 2-3 under-runs (the measured failure targets cluster
    /// within 2 steps) without letting a single outlier own the floor.
    static let cushionFloorEwmaWeight: Double = 0.5
    /// Quiet window (ns) per one-step decay of the FLOOR itself (~10min). The
    /// slow clock that lets an improved link re-earn shallow cushions - and
    /// the liveness guarantee for every floor-blocked decay.
    static let cushionFloorDecayQuietNanos: UInt64 = 600_000_000_000
    /// How long a walk-down stays a step above the level that last under-ran. Long enough to stop
    /// the one-minute retry; 10 min held a Wi-Fi storm's cushion ~70 ms deep for 20 min after it.
    static let recentFailureHoldNanos: UInt64 = 180_000_000_000
    /// Near-miss margin (ms): the decay window's MIN fill must clear this
    /// (one full step above empty) before a step down is allowed - a window
    /// that nearly drained proves the NEXT step down would under-run.
    static let cushionNearMissMarginMs: Double = AudioDecoder.playoutCushionStepMs
    /// Window (ns) the one-shot link resolve keeps trying after init before
    /// settling on the init key (the exporter feeds the route within ~2s when
    /// telemetry is on; 120s covers a slow bring-up with margin).
    static let cushionLinkResolveWindowNanos: UInt64 = 120_000_000_000
    /// UserDefaults key prefix; full key = prefix + "host|link". Local-only
    /// preference storage - the host never rides telemetry or logs.
    static let cushionMemoryKeyPrefix = "audioCushionMemory."

    /// COLD-SEED jitter coefficient. On a FRESH link (no per-host memory to
    /// adopt) the starting cushion is biased by `coldSeedJitterK * smoothedJitterMs`
    /// so a standing-jitter remote/VPN link starts near the depth it needs instead
    /// of blip-walking up from the bare base (the first-contact ratchet the per-host
    /// memory only papers over on the SECOND session). 2.0 ≈ 2σ of the jitter
    /// envelope. DO-NO-HARM (hard constraint): a clean/wired link's smoothed jitter
    /// is sub-ms, so the biased term stays well under `playoutCushionBaseMs` and the
    /// seed's `max(base, …)` returns the base UNCHANGED - byte-identical to the old
    /// fixed seed. Given the margin below, only standing jitter above ~10ms lifts it.
    static let coldSeedJitterK: Double = 2.0
    /// Fixed RTT-variance / scheduling-slack margin (ms) added to the jitter term in
    /// the cold seed. RTT variance isn't cheaply reachable from the reconciler's
    /// published decision (smoothed jitter is), so this stands in for it - one
    /// cushion step. Small enough that it never lifts a clean link off the base
    /// (the `max(base, …)` still picks the base when jitter is sub-ms).
    static let coldSeedRttVarMarginMs: Double = AudioDecoder.playoutCushionStepMs

    /// Jitter-aware COLD seed (ms) for a fresh link with NO per-host memory to
    /// adopt: bias the starting cushion off the reconciler's live smoothed jitter
    /// so a standing-jitter link doesn't blip-walk up from the bare base. Pure read
    /// of `EnvSignalController`'s published decision; touches no control flow, no
    /// grow/decay/floor, no steady-state.
    ///
    /// DO-NO-HARM: a clean/wired link's smoothed jitter is sub-ms, so
    /// `k*jitter + margin` stays under `base` and `max(base, …)` returns `base`
    /// UNCHANGED - byte-identical to the old fixed 30ms seed. A cold/zero estimate
    /// (pre-roll before the reconciler has data) returns `base` via the `jitter > 0`
    /// guard. The result is clamped to `cap` so it can never seed past the over-run
    /// envelope. Callers only reach this on the no-memory path (memory still wins).
    static func jitterAwareColdSeedMs(base: Double, cap: Double, jitter: Double) -> Double {
        guard jitter.isFinite, jitter > 0 else { return base }
        let biased = (coldSeedJitterK * jitter).rounded(.up) + coldSeedRttVarMarginMs
        return min(max(base, biased), cap)
    }

    // MARK: - Persistence (UserDefaults, per host+link)

    /// One session's starting cushion, resolved at decoder init.
    struct CushionSeed {
        let key: String
        let host: String
        let link: String
        let targetMs: Double
        let floorMs: Double
        let fromMemory: Bool
        var linkKnown: Bool { link != "unknown" }
    }

    /// A pending memory write captured under the meter lock, committed off it.
    struct CushionMemoryWrite {
        let key: String
        let targetMs: Double
        let floorMs: Double
    }

    static func cushionMemoryKey(host: String, link: String) -> String {
        "\(cushionMemoryKeyPrefix)\(host)|\(link)"
    }

    /// Adaptive-cushion cap (ms) for a WIFI/TUNNEL link - the runtime cap when
    /// `EnvSignalController.streamLink` is one of those. 300ms is deep enough that
    /// the grow ratchet can reach the depth a VPN's multi-hundred-ms gaps need
    /// instead of hard-stopping below it (the wired 150ms cap, `playoutCushionMaxMs`,
    /// is below that envelope). Still bounded (worst-case standing latency,
    /// trimmed/decayed back once gaps stop).
    static let playoutCushionMaxMsTunnel: Double = 300
    /// Adaptive-cushion cap (ms) for a clean WI-FI link - between wired 150ms and
    /// tunnel 300ms. Wi-Fi's gap envelope (contention, power-save) is deeper than
    /// wired but nowhere near a tunnel's, so the 300ms cap let the ratchet pin it
    /// far deeper than needed. 200ms covers Wi-Fi gaps; still keyed and decaying.
    static let playoutCushionMaxMsWifi: Double = 200
    /// Slack (ms) the OVER-RUN ceiling sits ABOVE the active cushion cap, so a max-deepened
    /// cushion can PRE-ROLL and absorb its post-gap catch-up clump without tripping the backstop.
    /// The runtime ceiling (`effectiveOverrunCeilingMs`): wired 190ms, Wi-Fi 240ms, tunnel 340ms.
    package static let bufferOverrunCeilingSlackMs: Double = 40

    /// LINK-AWARE cushion cap (ms) for a resolved stream-link class. A wired NIC's
    /// delivery-gap envelope fits the 150ms wired cap; a wifi/tunnel link's is
    /// deeper, so it gets the 300ms cap. Unknown fails toward the deeper cap (same
    /// deep-by-default bring-up policy as the seed - too shallow glitches, too deep
    /// walks down through the trim).
    static func cushionMaxMs(forLink link: String) -> Double {
        switch link {
        case "wired": return playoutCushionMaxMs
        case "wifi": return playoutCushionMaxMsWifi
        default: return playoutCushionMaxMsTunnel
        }
    }

    /// Half-life (s) of a persisted record's AGE LERP toward base: an unrefreshed
    /// target/floor lerps halfway back every ~3 DAYS. Was 6h - which fully aged a
    /// learned wifi depth to base across any >1-day gap, so every next session
    /// re-learned the cushion through 5 audible under-runs over ~70s (measured
    /// 2026-07-21 wifi: seed 30ms → ratchet-walk to 80ms). A link's gap character
    /// is stable across days on a tuned network; the quiet decay (1 step/min)
    /// already walks off any overshoot within minutes, so aging is the slow
    /// backstop for a MOVED/changed link, not the primary corrector.
    static let cushionMemoryAgeHalfLifeSeconds: Double = 72 * 3600

    /// The cap (ms) a link-keyed record may seed at: its OWN learned class's cap,
    /// so a tunnel-depth never seeds a clean wired link. Unknown-keyed records
    /// (telemetry-off bring-up) fail toward the deeper tunnel cap.
    private static func recordSeedCapMs(forLink link: String) -> Double {
        link == "unknown" ? playoutCushionMaxMsTunnel : cushionMaxMs(forLink: link)
    }

    /// Read one persisted record, AGE-LERPed toward base and clamped to its own
    /// link-class cap (the link rides the key). Defensive against hand-edits.
    static func readCushionMemory(
        key: String, defaults: UserDefaults = PersistentStorage.defaults
    ) -> (targetMs: Double, floorMs: Double)? {
        guard let dict = defaults.dictionary(forKey: key),
              let target = dict["target_ms"] as? Double, target.isFinite else { return nil }
        var floor = (dict["floor_ms"] as? Double).flatMap { $0.isFinite ? $0 : nil } ?? 0
        // AGE LERP: pull a stale target/floor toward base by its wall age (the
        // link's loss character drifts; a record re-learns its own depth anyway).
        var agedTarget = target
        if let saved = dict["saved_at"] as? Double, saved > 0 {
            let ageSeconds = Date().timeIntervalSinceReferenceDate - saved
            if ageSeconds > 0 {
                let keep = pow(0.5, ageSeconds / cushionMemoryAgeHalfLifeSeconds)
                agedTarget = playoutCushionBaseMs + (target - playoutCushionBaseMs) * keep
                floor *= keep
            }
        }
        // Clamp to the record's OWN link-class cap (parsed from the key) so a
        // tunnel-learned depth can never seed a clean wired link.
        let link = key.split(separator: "|").last.map(String.init) ?? "unknown"
        let cap = recordSeedCapMs(forLink: link)
        let clampedTarget = min(max(agedTarget, playoutCushionBaseMs), cap)
        // WELD REPAIR: a floor at/near the cap (or at/above the target) is a
        // poisoned record - cascade under-runs weld the floor toward the cap and
        // freeze the target against it (a 180-on-cap-200 floor blocked decay for
        // a whole session while escaping the old >=cap test). Drop the floor to
        // base so the session re-learns from a healthy floor instead of
        // re-seeding into the lock. 0.85x: legit steady-state floors sit far
        // below the cap; only a weld lives in the top band.
        if floor >= cap * 0.85 || floor >= clampedTarget {
            floor = min(playoutCushionBaseMs, clampedTarget)
        }
        return (clampedTarget, min(max(floor, 0), clampedTarget))
    }

    /// Write-through on every learn/decay edge (rare: at most ~1/min decay,
    /// per-under-run grow), so a crash or force-quit never loses the session's
    /// learning. A mid-spike write self-corrects: each later decay step
    /// persists the lower value, and a seeded spike decays normally next run.
    static func persistCushionMemory(
        key: String, targetMs: Double, floorMs: Double, defaults: UserDefaults = PersistentStorage.defaults
    ) {
        guard !key.isEmpty else { return }
        // `saved_at` (wall reference seconds) drives the read-side age lerp - a
        // record refreshed this session reads near full depth, a stale one decays.
        defaults.set(
            ["target_ms": targetMs, "floor_ms": floorMs,
             "saved_at": Date().timeIntervalSinceReferenceDate],
            forKey: key)
    }

    /// Resolve this session's seed: the init key's own record first; when the
    /// link is still unknown, BORROW the deepest of the link-split records
    /// (deep-by-default fails toward a few ms of extra audio latency that the
    /// trim walks off in ~1s once the link resolves shallow - the alternative,
    /// shallow-by-default, fails toward audible blips).
    static func loadCushionSeed(environment: AudioEnvironment, defaults: UserDefaults = PersistentStorage.defaults) -> CushionSeed {
        let host = environment.host
        let link = environment.link
        let key = cushionMemoryKey(host: host, link: link)
        // The |unknown bucket is BORROW-ONLY: a legacy `host|unknown` record
        // (written by pre-resolve sessions) direct-hitting here seeded 40ms
        // while the real wifi record held 97ms - the shallow prime that set
        // off the 2026-07-05 startup drain cascade. Real links direct-hit;
        // unknown goes straight to the deepest-of-wifi/wired borrow.
        if link != "unknown", let record = readCushionMemory(key: key, defaults: defaults) {
            return CushionSeed(key: key, host: host, link: link,
                               targetMs: record.targetMs, floorMs: record.floorMs,
                               fromMemory: true)
        }
        if link == "unknown" {
            let borrowed = ["wifi", "wired"]
                .compactMap { readCushionMemory(key: cushionMemoryKey(host: host, link: $0), defaults: defaults) }
                .max { $0.targetMs < $1.targetMs }
            if let borrowed {
                // COLD-SEED SANITY: an UNKNOWN link (probe dark on an AP switch) must
                // not borrow the tunnel-depth of the deepest record - that cold-seeds a
                // fresh wired session at ~200ms and welds the floor there. Cap the
                // borrow to the WIRED cap so the unknown bring-up starts in the wired
                // region; resolveCushionLink re-keys to the real link's record after.
                let cap = playoutCushionMaxMs
                return CushionSeed(key: key, host: host, link: link,
                                   targetMs: min(borrowed.targetMs, cap),
                                   floorMs: min(borrowed.floorMs, cap),
                                   fromMemory: true)
            }
        }
        // No memory for this host+link. Bias the cold seed off the live link
        // estimate (jitter-aware); a clean link reads the base unchanged. At INIT
        // the reconciler usually has no jitter yet (link still "unknown"), so this
        // typically resolves to the base here and actually bites at the one-shot
        // link resolve (resolveCushionLink) ~1-2s later, where jitter is meaningful.
        return CushionSeed(key: key, host: host, link: link,
                           targetMs: jitterAwareColdSeedMs(
                               base: playoutCushionBaseMs, cap: cushionMaxMs(forLink: link),
                               jitter: environment.jitterMs),
                           floorMs: 0, fromMemory: false)
    }

    /// Announce the seed (sensor-honesty: a new dial self-describes) and latch
    /// it for the `audio_ttf` event + the 1Hz floor gauge. Secret-free: the
    /// LINK rides the line, the host half of the key never leaves UserDefaults.
    func announceCushionSeed(_ seed: CushionSeed) {
        #if os(macOS)
        AudioCushionTelemetry.shared.latchSeed(AudioCushionTelemetry.Seed(
            link: seed.link, targetMs: seed.targetMs, floorMs: seed.floorMs,
            fromMemory: seed.fromMemory))
        #endif
        Diag.notice(
            "audio cushion seed: target \(Int(seed.targetMs.rounded()))ms floor "
            + "\(Int(seed.floorMs.rounded()))ms - link \(seed.link), "
            + (seed.fromMemory ? "from per-host memory" : "defaults (no memory yet)"),
            "Stream")
    }

    // MARK: - Meter-side adjustments (audioMeterLock HELD by the caller)

    /// UNDER-RUN edge: learn the floor from the target that just FAILED (the
    /// pre-grow level) and restart both quiet clocks. Returns the memory write
    /// for the caller to commit off the lock.
    func cushionNoteUnderrunLocked(now: UInt64, failedTargetMs: Double) -> CushionMemoryWrite {
        cushionHadUnderrun = true
        // STARTUP GATE: boot-ramp drains (host pacing sub-realtime) must not
        // teach the floor - a 15s cascade welded a 180ms floor that blocked
        // decay for a whole session. The target ratchet already grew above.
        if now >= floorLearnGateUntilNanos {
            learnedFloorMs = learnedFloorMs <= 0
                ? failedTargetMs
                : learnedFloorMs + Self.cushionFloorEwmaWeight * (failedTargetMs - learnedFloorMs)
            learnedFloorMs = min(learnedFloorMs, effectiveCushionMaxMs)
            lastFailedTargetMs = failedTargetMs
            lastUnderrunNanos = now
        }
        floorQuietSinceNanos = now
        quietWindowMinFillMs = .infinity
        return CushionMemoryWrite(key: cushionSeedKey, targetMs: playoutTargetMs,
                                  floorMs: learnedFloorMs)
    }

    /// A step above the level that last under-ran, until the hold has passed: on Wi-Fi the
    /// walk-down otherwise retried the failed level a minute later.
    func recentFailureFloorMs(now: UInt64) -> Double {
        guard lastUnderrunNanos > 0, now &- lastUnderrunNanos < Self.recentFailureHoldNanos else { return 0 }
        return lastFailedTargetMs + Self.playoutCushionStepMs
    }

    /// QUIET completion while elevated: the floor decays on its ~10 min clock, then the target steps
    /// down unless the window nearly drained, a recent failure is a step away, or the floor blocks it.
    /// The last two leave the window standing. Returns a memory write when anything moved.
    func cushionQuietAdjustLocked(now: UInt64) -> CushionMemoryWrite? {
        var changed = false
        if learnedFloorMs > 0,
           now &- floorQuietSinceNanos >= Self.cushionFloorDecayQuietNanos {
            learnedFloorMs = max(learnedFloorMs - Self.playoutCushionStepMs, 0)
            floorQuietSinceNanos = now
            changed = true
        }
        if now &- quietSinceNanos >= Self.playoutDecayQuietNanos {
            let candidate = playoutTargetMs - Self.playoutCushionStepMs
            if quietWindowMinFillMs < Self.cushionNearMissMarginMs {
                // NEAR-MISS HOLD: the window's trough proved the next step
                // would starve - keep depth, pay nothing audible.
                quietSinceNanos = now
                quietWindowMinFillMs = .infinity
            } else if candidate < recentFailureFloorMs(now: now) {
                // RECENT-FAILURE HOLD, on every path down: the window stands until the hold expires.
            } else if learnedFloorMs > 0,
                      candidate < learnedFloorMs + Self.playoutCushionStepMs {
                // FLOOR HOLD, unless a quiet window walks floor and target down together instead of
                // waiting ~10 min per step. Wired trusts the near-miss margin; other links need the
                // trough two steps clear. A railing resampler means the depth is carrying skew: hold.
                let troughClear = cushionLinkClass == "wired"
                    || quietWindowMinFillMs >= 2 * Self.playoutCushionStepMs
                if troughClear, resamplerSkewConverged {
                    learnedFloorMs = max(learnedFloorMs - Self.playoutCushionStepMs,
                                         Self.playoutCushionBaseMs)
                    playoutTargetMs = max(candidate, Self.playoutCushionBaseMs)
                    floorQuietSinceNanos = now
                    quietSinceNanos = now
                    quietWindowMinFillMs = .infinity
                    changed = true
                }
            } else {
                playoutTargetMs = max(candidate, Self.playoutCushionBaseMs)
                quietSinceNanos = now
                quietWindowMinFillMs = .infinity
                changed = true
            }
        }
        guard changed else { return nil }
        return CushionMemoryWrite(key: cushionSeedKey, targetMs: playoutTargetMs,
                                  floorMs: learnedFloorMs)
    }

    /// Commit a captured write OUTSIDE the meter lock: UserDefaults (its own
    /// lock; never nested under the meter's) + the 1Hz floor gauge.
    func commitCushionMemory(_ write: CushionMemoryWrite) {
        // Never persist under an |unknown key: that learning is unlabeled (link
        // class unresolved - telemetry off / probe dark), and a stale |unknown
        // record later short-circuits the seed (the 40ms-vs-97ms 2026-07-05
        // cascade). Learning continues in-memory; once the resolve re-keys,
        // writes land in the real link's bucket.
        AudioDiagnostics.queue.async {
            if !write.key.hasSuffix("|unknown") {
                Self.persistCushionMemory(key: write.key, targetMs: write.targetMs, floorMs: write.floorMs,
                                          defaults: self.defaults)
            }
        }
        #if os(macOS)
        AudioCushionTelemetry.shared.setFloorMs(write.floorMs)
        #endif
    }

    // MARK: - One-shot link resolve (the seed re-key)

    /// Re-key the cushion memory once the stream link is actually known. The
    /// route probe feeds EnvSignal ~1-2s after the exporter starts - long
    /// after the audio pre-roll primed on the init seed - so this swaps the
    /// MEMORY (and adopts the resolved link's record) without touching the
    /// standing fill: an upgrade materializes at the next re-prime (≤1 blip,
    /// the verification bar), a downgrade walks off through the trim. Called
    /// from `publishAudioState` only while unresolved; expires after the
    /// resolve window so the steady-state cost returns to one Bool read.
    func resolveCushionLink() {
        let now = DispatchTime.now().uptimeNanoseconds
        audioMeterLock.lock()
        guard !cushionLinkResolved else { audioMeterLock.unlock(); return }
        if now >= cushionLinkResolveDeadlineNanos {
            // Window over (telemetry off / probe dark): settle on the init
            // key. Not a give-up - learning continues, and the floor's slow
            // decay still walks any borrowed depth down if it was too deep.
            // Set the link-aware cap from whatever the route reads NOW so a
            // late/never resolve can't freeze at the tunnel-300 default (only
            // ever equals-or-lowers the cap; pure field write under the lock).
            let resolvedLink = platform.environment().link
            effectiveCushionMaxMs = Self.cushionMaxMs(forLink: resolvedLink)
            effectiveOverrunCeilingMs = effectiveCushionMaxMs + Self.bufferOverrunCeilingSlackMs
            cushionLinkClass = resolvedLink
            if resolvedLink != "unknown" {
                cushionSeedKey = Self.cushionMemoryKey(host: cushionHostLabel, link: resolvedLink)
            }
            cushionLinkResolved = true
            audioMeterLock.unlock()
            return
        }
        let host = cushionHostLabel
        audioMeterLock.unlock()
        let link = platform.environment().link
        guard link != "unknown" else { return }
        // UserDefaults read OUTSIDE the meter lock (CFPrefs can block on IPC;
        // the tiny-lock discipline stands even on this one-shot path).
        let key = Self.cushionMemoryKey(host: host, link: link)
        let stored = Self.readCushionMemory(key: key, defaults: defaults)
        // Jitter-aware cold seed for the no-memory branch below - computed HERE,
        // OUTSIDE the meter lock (it reads EnvSignal's own lock; the tiny-lock
        // discipline this file keeps). By now (~1-2s in) the reconciler HAS jitter,
        // unlike at the init seed, so this is where the cold seed actually bites.
        // Clean link → base (do-no-harm).
        let coldSeedMs = Self.jitterAwareColdSeedMs(base: Self.playoutCushionBaseMs,
            cap: Self.cushionMaxMs(forLink: link), jitter: platform.environment().jitterMs)

        audioMeterLock.lock()
        // Re-check after the lock gap: the decode and completion threads both
        // publish state, so two resolves can race here - first one wins.
        guard !cushionLinkResolved else { audioMeterLock.unlock(); return }
        cushionLinkResolved = true
        cushionSeedKey = key
        cushionLinkClass = link
        // Refresh the LINK-AWARE caps now the route is real (the init seed defaulted
        // to the deeper tunnel cap; a resolved-wired link tightens it back to 150ms).
        effectiveCushionMaxMs = Self.cushionMaxMs(forLink: link)
        effectiveOverrunCeilingMs = effectiveCushionMaxMs + Self.bufferOverrunCeilingSlackMs
        var coldSeedApplied = false
        if let stored {
            if cushionHadUnderrun {
                // This session already produced real evidence: the resolved
                // record may only DEEPEN it, never erase it.
                playoutTargetMs = max(playoutTargetMs, stored.targetMs)
                learnedFloorMs = max(learnedFloorMs, stored.floorMs)
            } else {
                // An aged-out record must not UNDERCUT what the live link
                // demands: adopt the deeper of the stored depth and the
                // jitter-aware cold seed (clean link ⇒ coldSeedMs == base ⇒
                // byte-identical to the plain adoption).
                playoutTargetMs = max(stored.targetMs, coldSeedMs)
                learnedFloorMs = stored.floorMs
            }
            quietSinceNanos = now
            floorQuietSinceNanos = now
            quietWindowMinFillMs = .infinity
        } else if !cushionHadUnderrun {
            // No memory for the RESOLVED link and no real evidence yet this
            // session: seed off the now-meaningful live jitter (cold seed) rather
            // than dropping flat to base, so a standing-jitter link starts near the
            // depth it needs. The borrowed bring-up guess is still discarded - we
            // seed from THIS link's OWN measured jitter, not the borrow, so a
            // wrong-link seed can't persist into this bucket. DO-NO-HARM: a clean
            // link's coldSeedMs == base, byte-identical to the old `= base`. The
            // ladder still re-learns this link from its own evidence on top.
            playoutTargetMs = coldSeedMs
            learnedFloorMs = 0
            coldSeedApplied = true
            quietSinceNanos = now
            floorQuietSinceNanos = now
            quietWindowMinFillMs = .infinity
        }
        // CLAMP to the now-resolved cap on EVERY path: the seed defaulted deep
        // (tunnel cap / borrowed record during the unknown window), so a link
        // resolving wired/wifi tightens target + floor to the real cap at once,
        // not walking down through the trim. The grow ratchet re-earns real depth.
        playoutTargetMs = max(Self.playoutCushionBaseMs,
                              min(playoutTargetMs, effectiveCushionMaxMs))
        learnedFloorMs = min(learnedFloorMs, effectiveCushionMaxMs)
        // CONFIRMED-WIRED FLOOR DROP (gated): the min()-with-cap above only lowers to
        // the wired CEILING (150); a session that cold-seeded deep under the unknown
        // window (probe dark on an AP switch) then welded the floor into that ceiling
        // via skew under-runs lands here with a ~150ms floor it never EARNED on wire.
        // With NO real under-run evidence this session, that borrowed depth is
        // unproven on this link - drop the floor to base NOW (the wired region) so the
        // ladder re-earns real depth instead of holding a quarter-second of borrowed
        // lag until the next session's read-time weld repair. A floor already at/under
        // base is unchanged; real evidence (cushionHadUnderrun) is left untouched.
        // GATE (Change 3): only when the resampler is carrying the skew - if it's
        // railing, the deep cushion is LOAD-BEARING and the existing behavior stands.
        if link == "wired", resamplerSkewConverged, !cushionHadUnderrun {
            learnedFloorMs = min(learnedFloorMs, Self.playoutCushionBaseMs)
        }
        // RESOLVE TOP-UP: adopting a deeper target than the standing fill used
        // to "materialize at the next re-prime (<=1 blip)" - but the host feeds
        // sub-realtime at startup (startup-pacing=paced), so the deficit taught
        // itself through a drain CASCADE instead. Arm the one-shot flag; the
        // next decode-path maybePrime closes the gap with the silence backfill
        // (zero further blips). AV work never happens here - this can run on
        // the completion thread.
        let aheadFrames = framesScheduled &- framesPlayed
        let aheadMs = meterSampleRate > 0
            ? Double(aheadFrames) / meterSampleRate * 1000.0 : 0
        if primed, playoutTargetMs - aheadMs >= Self.playoutCushionStepMs {
            pendingResolveTopUp = true
        }
        let target = playoutTargetMs
        let floor = learnedFloorMs
        let cap = effectiveCushionMaxMs
        audioMeterLock.unlock()
        recordResolvedCushion(link: link, hasMemory: stored != nil, target: target,
                              floor: floor, cap: cap, coldSeedApplied: coldSeedApplied)
    }

    private func recordResolvedCushion(link: String, hasMemory: Bool, target: Double,
                                       floor: Double, cap: Double, coldSeedApplied: Bool) {
        #if os(macOS)
        AudioCushionTelemetry.shared.setFloorMs(floor)
        Diag.notice(
            "audio cushion link resolved: \(link) - target \(Int(target.rounded()))ms "
            + "floor \(Int(floor.rounded()))ms"
            + (hasMemory ? " (per-host memory adopted)" : " (no memory for this link yet)"),
            "Stream")
        // Cold-seed breadcrumb: greppable record of the jitter-aware decision when
        // it actually lifted the seed above base on this fresh link. Updates the
        // seed gauge to the resolve-time value (the init latch held the base).
        if coldSeedApplied {
            AudioCushionTelemetry.shared.setSeedMs(target)
            if target > Self.playoutCushionBaseMs {
                Diag.notice(
                    "audio cushion cold-seed (jitter-aware): \(Int(target.rounded()))ms from "
                    + "smoothed jitter "
                    + "\(String(format: "%.1f", platform.environment().jitterMs))ms "
                    + "(base \(Int(Self.playoutCushionBaseMs))ms, cap \(Int(cap))ms) - link \(link)",
                    "Audio")
            }
        }
        #endif
    }
}
