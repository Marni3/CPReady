/// Dynamic App-Side Voice Coaching Engine (v1) for CPReady.
///
/// ## Architecture & Rationale
/// Historically, audio coaching cue selection (`audio_prompt_code`, Byte 7) was
/// evaluated on the ESP32 inside `CompressionTracker::evaluateAudioGuidance`.
/// Moving this decision engine to the Flutter application provides four major
/// advantages:
/// 1. **Unsteady-Rhythm Depth-Cue Suppression**: Single-MPU closed-cycle
///    double integration exhibits temporary boundary-velocity fluctuations
///    ($\Delta v \neq 0$) when compression rhythm is unsteady (`!isSteadyCadence`).
///    Evaluating cues in the app allows depth prompts ("Compression too shallow"
///    / "Compression too deep") to be dynamically suppressed whenever cadence is
///    unsteady, while keeping rate prompts ("Compression rate too slow" /
///    "Compression rate too fast") active to guide the trainee back to a steady
///    rhythm first.
/// 2. **Packet-Loss Immunity**: Firmware cues were emitted on a single BLE
///    packet and immediately cleared (`clearAudioPrompt()`). Evaluating cues
///    from the cumulative stroke stream in Dart guarantees that a single dropped
///    BLE notification cannot swallow a coaching prompt.
/// 3. **Rapid Iteration Without Re-Flashing**: Researchers can tune streak
///    counts, persistence windows, cooldown intervals, and priority order
///    entirely in Dart.
/// 4. **Clean Separation of Concerns**: The ESP32 acts as a dedicated kinematic
///    sensor processor, while the mobile app owns user-facing coaching UX.
///
/// > **Note for Researchers**: This v1 app-side coaching engine is a solid
/// > production baseline, not a frozen final ceiling. Thresholds, hysteresis
/// > windows, and priority rules are parameterized in [LiveCoachingConfig] so
/// > future studies can experiment with adaptive or personalized coaching.

import '../../config/config.dart';
import '../metrics/cpr_metrics.dart';

/// Tunable parameters for [LiveCoachingController].
class LiveCoachingConfig {
  /// Minimum consecutive strokes with the same error required to trigger a cue.
  final int consecutiveErrorStrokes;

  /// Retained for configuration compatibility; cues now require a stroke streak.
  final int sustainedErrorWindowMs;

  /// Minimum cooldown interval (ms) between any two spoken coaching prompts.
  final int promptCooldownMs;

  /// Repeat interval for an unresolved error.
  final int sameErrorCooldownMs;

  /// Consecutive valid, on-target strokes needed to re-arm an error cue.
  final int recoveryStrokes;

  /// Sustained on-target duration (ms) required before positive praise
  /// ("Correct compressions") is spoken.
  final int positivePraiseIntervalMs;

  /// Minimum target compression depth in cm (AHA adult standard: 5.0 cm).
  final double targetDepthMinCm;

  /// Maximum target compression depth in cm (AHA adult standard: 6.0 cm).
  final double targetDepthMaxCm;

  /// Minimum target compression rate in CPM (AHA adult standard: 100 CPM).
  final int targetRateMinCpm;

  /// Maximum target compression rate in CPM (AHA adult standard: 120 CPM).
  final int targetRateMaxCpm;

  /// Whether incomplete-recoil voice prompts are allowed when recoil is
  /// estimated solely from acceleration (false on 1-MPU without force sensor).
  final bool allowEstimatedRecoilPrompts;

  const LiveCoachingConfig({
    this.consecutiveErrorStrokes = 5,
    this.sustainedErrorWindowMs = 3000,
    this.promptCooldownMs = 4000,
    this.sameErrorCooldownMs = 15000,
    this.recoveryStrokes = 3,
    this.positivePraiseIntervalMs = 20000,
    this.targetDepthMinCm = AppTargets.depthMinCm,
    this.targetDepthMaxCm = AppTargets.depthMaxCm,
    this.targetRateMinCpm = AppTargets.rateMinCpm,
    this.targetRateMaxCpm = AppTargets.rateMaxCpm,
    this.allowEstimatedRecoilPrompts = true,
  });
}

/// Evaluates incoming [CprMetrics] packets per completed stroke and decides
/// which voice coaching cue code (if any) should be spoken.
class LiveCoachingController {
  final LiveCoachingConfig config;
  final DateTime Function() _clock;

  final Map<int, DateTime> _lastDeliveredCue = <int, DateTime>{};

  final Map<int, int> _recoveryStreaks = <int, int>{};

  int _lastEvaluatedStrokeCount = 0;
  DateTime? _lastPromptAt;
  DateTime? _lastPraiseAt;
  DateTime? _targetStartAt;

  int _leaningStreak = 0;
  int _shallowStreak = 0;
  int _deepStreak = 0;
  int _slowRateStreak = 0;
  int _fastRateStreak = 0;

  DateTime? _leaningStartAt;
  DateTime? _shallowStartAt;
  DateTime? _deepStartAt;
  DateTime? _slowRateStartAt;
  DateTime? _fastRateStartAt;

  LiveCoachingController({
    this.config = const LiveCoachingConfig(),
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  /// Resets all streak counters and timers at the start of a session.
  void reset() {
    _lastEvaluatedStrokeCount = 0;
    _lastDeliveredCue.clear();
    _recoveryStreaks.clear();
    _lastPromptAt = null;
    _lastPraiseAt = null;
    _targetStartAt = null;
    _clearAllStreaks();
  }

  void _clearAllStreaks() {
    _recoveryStreaks.clear();
    _leaningStreak = 0;
    _shallowStreak = 0;
    _deepStreak = 0;
    _slowRateStreak = 0;
    _fastRateStreak = 0;
    _leaningStartAt = null;
    _shallowStartAt = null;
    _deepStartAt = null;
    _slowRateStartAt = null;
    _fastRateStartAt = null;
  }

  void _clearDepthStreaks() {
    _shallowStreak = 0;
    _deepStreak = 0;
    _shallowStartAt = null;
    _deepStartAt = null;
  }

  void _trackRecovery(int cue, bool onTarget) {
    if (!onTarget) {
      _recoveryStreaks.remove(cue);
      return;
    }
    final streak = (_recoveryStreaks[cue] ?? 0) + 1;
    _recoveryStreaks[cue] = streak;
    if (streak >= config.recoveryStrokes) {
      _lastDeliveredCue.remove(cue);
    }
  }

  /// Called only after a cue has successfully started playback.
  void markCuePlayed(int cueCode) {
    final now = _clock();
    _lastDeliveredCue[cueCode] = now;
    _lastPromptAt = now;
    if (cueCode == AppBleConfig.cueGoodJob) {
      _lastPraiseAt = now;
      _targetStartAt = now;
    }
  }

  /// Evaluates a live [metrics] packet and returns a cue code from
  /// [AppBleConfig] (`cuePushHarder`, `cuePushShallower`, `cueReleaseFully`,
  /// `cueSpeedUp`, `cueSlowDown`, `cueGoodJob`), or `0` when no cue should fire.
  ///
  /// Only evaluates when [metrics.packetType] is [AppBleConfig.packetRealtime]
  /// and [metrics.totalCompressions] has advanced past the last evaluated stroke
  /// (ignoring the 5 Hz heartbeat repeats of the same stroke).
  ///
  /// When [cadenceWarningActive] or `!metrics.isSteadyCadence` is true, depth
  /// cues are suppressed and depth streaks are cleared so unsteady transition
  /// spikes/dips never trigger false depth coaching.
  int evaluate(
  CprMetrics metrics, {
  bool cadenceWarningActive = false,
  bool allowPrompt = true,
  }) {
    if (metrics.packetType != AppBleConfig.packetRealtime) return 0;

    final int count = metrics.totalCompressions;
    if (count <= 0 || count <= _lastEvaluatedStrokeCount) {
      return 0;
    }
    if (count > _lastEvaluatedStrokeCount + 1) {
      _clearAllStreaks();
      _targetStartAt = null;
    }
    _lastEvaluatedStrokeCount = count;

    final DateTime now = _clock();

    // Initialize grace timers on the first compression of the session.
    _lastPraiseAt ??= now;

    // A post-pause stroke or sub-period bounce resets error streaks.
    if (metrics.isFirstStroke) {
      _clearAllStreaks();
      _targetStartAt = null;
      return 0;
    }
    if (metrics.isSubPeriodBounce) {
      _clearAllStreaks();
      _targetStartAt = null;
      return 0;
    }

    final bool rhythmUnsteady =
        cadenceWarningActive || !metrics.isSteadyCadence;
    final bool rateValid = !metrics.isFirstStroke && metrics.rateCpm > 0;
    final bool depthKnown = metrics.depthCm > 0.0;

    // 1. Evaluate individual error conditions
    final bool recoilTrusted =
        !metrics.isRecoilEstimated || config.allowEstimatedRecoilPrompts;
    final bool isLeaning = recoilTrusted && !metrics.recoilComplete;

    // Suppress depth error accumulation when rhythm is unsteady
    final bool isShallow =
        !rhythmUnsteady && depthKnown && metrics.depthCm < config.targetDepthMinCm;
    final bool isTooDeep =
        !rhythmUnsteady && depthKnown && metrics.depthCm > config.targetDepthMaxCm;
    if (rhythmUnsteady) {
      _clearDepthStreaks();
    }

    final bool isSlow = rateValid && metrics.rateCpm < config.targetRateMinCpm;
    final bool isFast = rateValid && metrics.rateCpm > config.targetRateMaxCpm;

    final bool isOnTarget = !rhythmUnsteady &&
        depthKnown &&
        rateValid &&
        metrics.recoilComplete &&
        !isShallow &&
        !isTooDeep &&
        !isSlow &&
        !isFast;

    // Recovery requires valid readings within the metric's target range.
    final depthRecovered = !rhythmUnsteady && depthKnown &&
        !isShallow && !isTooDeep;
    final rateRecovered = rateValid && !isSlow && !isFast;
    _trackRecovery(AppBleConfig.cuePushHarder, depthRecovered);
    _trackRecovery(AppBleConfig.cuePushShallower, depthRecovered);
    _trackRecovery(AppBleConfig.cueSpeedUp, rateRecovered);
    _trackRecovery(AppBleConfig.cueSlowDown, rateRecovered);
    _trackRecovery(AppBleConfig.cueReleaseFully,
        recoilTrusted && metrics.recoilComplete);

    // 2. Update persistence timers and streak counters
    if (isLeaning) {
      _leaningStartAt ??= now;
      _leaningStreak++;
    } else {
      _leaningStreak = 0;
      _leaningStartAt = null;
    }

    if (isShallow) {
      _shallowStartAt ??= now;
      _shallowStreak++;
    } else {
      _shallowStreak = 0;
      _shallowStartAt = null;
    }

    if (isTooDeep) {
      _deepStartAt ??= now;
      _deepStreak++;
    } else {
      _deepStreak = 0;
      _deepStartAt = null;
    }

    if (isSlow) {
      _slowRateStartAt ??= now;
      _slowRateStreak++;
    } else {
      _slowRateStreak = 0;
      _slowRateStartAt = null;
    }

    if (isFast) {
      _fastRateStartAt ??= now;
      _fastRateStreak++;
    } else {
      _fastRateStreak = 0;
      _fastRateStartAt = null;
    }

    if (isOnTarget) {
      _targetStartAt ??= now;
    } else {
      _targetStartAt = null;
    }

    // Keep tracking errors while audio is busy or muted,
    // but do not consume the cooldown or reset error streaks.
    if (!allowPrompt) return 0;
    final lastPrompt = _lastPromptAt;
    if (lastPrompt != null && now.difference(lastPrompt).inMilliseconds < config.promptCooldownMs) return 0;

    bool isSustained(DateTime? startAt, int streak) {
      return streak >= config.consecutiveErrorStrokes;
    }

    // Build currently valid candidates from the latest compression.
    // Priority order breaks ties for errors that have never been announced.
    final candidates = <int>[];
    if (isSustained(_leaningStartAt, _leaningStreak)) {
      candidates.add(AppBleConfig.cueReleaseFully);
    }
    if (isSustained(_slowRateStartAt, _slowRateStreak)) {
      candidates.add(AppBleConfig.cueSpeedUp);
    }
    if (isSustained(_fastRateStartAt, _fastRateStreak)) {
      candidates.add(AppBleConfig.cueSlowDown);
    }
    if (!rhythmUnsteady) {
      if (isSustained(_shallowStartAt, _shallowStreak)) {
        candidates.add(AppBleConfig.cuePushHarder);
      }
      if (isSustained(_deepStartAt, _deepStreak)) {
        candidates.add(AppBleConfig.cuePushShallower);
      }
    }

    // A prompt can repeat after the same-error cooldown, but a different unresolved
    // error can take its turn after the controller's three-second global gap.
    final eligible = candidates.where((cue) {
      final last = _lastDeliveredCue[cue];
      return last == null || now.difference(last).inMilliseconds >= config.sameErrorCooldownMs;
    }).toList();
    eligible.sort((a, b) {
      final aTime = _lastDeliveredCue[a];
      final bTime = _lastDeliveredCue[b];
      if (aTime == null && bTime != null) return -1;
      if (bTime == null && aTime != null) return 1;
      if (aTime == null && bTime == null) return candidates.indexOf(a).compareTo(candidates.indexOf(b));
      final order = aTime!.compareTo(bTime!);
      return order != 0 ? order : candidates.indexOf(a).compareTo(candidates.indexOf(b));
    });
    if (eligible.isNotEmpty) return eligible.first;

    if (isOnTarget &&
        _targetStartAt != null &&
        now.difference(_targetStartAt!).inMilliseconds >=
            config.positivePraiseIntervalMs &&
        now.difference(_lastPraiseAt!).inMilliseconds >=
            config.positivePraiseIntervalMs) {
      return AppBleConfig.cueGoodJob;
    }

    return 0;
  }
}

