import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:path_provider/path_provider.dart';

import '../analysis/noise_level.dart';
import '../audio_capture/audio_buffer.dart';
import '../audio_capture/mic_route.dart';
import 'snippet_encoder.dart';
import 'transcript_format.dart';

/// What the test-session tree currently holds, for the Settings line that
/// tells the operator how much this mode has written.
class SessionsSummary {
  /// Number of session directories retained.
  final int sessionCount;

  /// Total bytes of every file under the tree.
  final int bytes;

  const SessionsSummary({required this.sessionCount, required this.bytes});

  /// Rounded megabytes, for display. Deliberately here rather than at the
  /// call site so the number in Settings and the number in a test agree.
  int get megabytes => (bytes / (1024 * 1024)).round();
}

/// A session directory name: the session start's UTC stamp, nothing else.
final RegExp _sessionNamePattern = RegExp(r'^\d{8}T\d{6}Z$');

/// A cycle directory name: `<window end stamp>-<outcome>`, where the outcome
/// is one of [SessionRecorder]'s five `outcome*` constants. Spelled out
/// rather than left as `[a-z_]+` so a directory a human dropped in the tree
/// cannot present itself as a cycle.
final RegExp _cycleNamePattern = RegExp(r'^(\d{8}T\d{6}Z)-'
    r'(speech_gated|transcript_unreliable|clean|difficult|fired)$');

/// One stored cycle, located by name only.
///
/// Everything here comes from two directory names, so building one costs no
/// file read: that is what lets [SessionRecorder.indexCycles] index a whole
/// session tree for a History screen holding thousands of rows. The cycle's
/// contents are read separately, and only for the one cycle the operator
/// opens, through [RecordedCycle.read].
class RecordedCycleRef {
  /// Session directory name, the session's UTC start stamp.
  final String sessionName;

  /// Cycle directory name, `<window end stamp>-<outcome>`.
  final String cycleName;

  /// The cycle's window end as `yyyyMMdd'T'HHmmss'Z'`: the join key an
  /// analysis event derives from its own timestamp.
  final String stamp;

  /// One of [SessionRecorder]'s `outcome*` constants.
  final String outcome;

  /// Absolute path of the cycle directory.
  final String dirPath;

  const RecordedCycleRef({
    required this.sessionName,
    required this.cycleName,
    required this.stamp,
    required this.outcome,
    required this.dirPath,
  });

  /// The window end parsed out of [stamp], at second resolution, UTC.
  DateTime get windowEndFromName => SessionRecorder.instantOf(stamp);
}

/// The stored cycles of every retained session, by window-end stamp and in
/// per-session window order.
///
/// Two views over one walk, because the two questions asked of this index are
/// different: History asks "is there a recording for this event" (a lookup by
/// stamp), while the review surfaces ask "what came just before and just
/// after this one" (a position inside its session). Building both at once
/// costs nothing beyond the directory listing that answers the first.
class SessionCycleIndex {
  /// Every cycle by its window-end stamp. One entry per stamp: when two
  /// sessions share a second, the newer session's cycle is the one kept.
  final Map<String, RecordedCycleRef> byStamp;

  /// Each session's cycles in window order, complete and unshadowed, which
  /// is what makes [previousOf]/[nextOf] exact even for a stamp two sessions
  /// share.
  final Map<String, List<RecordedCycleRef>> bySession;

  const SessionCycleIndex({required this.byStamp, required this.bySession});

  static const SessionCycleIndex empty =
      SessionCycleIndex(byStamp: {}, bySession: {});

  bool get isEmpty => byStamp.isEmpty;
  bool get isNotEmpty => byStamp.isNotEmpty;

  /// The cycle judged at [stamp], or null when none was recorded.
  RecordedCycleRef? operator [](String stamp) => byStamp[stamp];

  /// The cycle a bundle names as the recording it was made from
  /// (`snapshot.json`'s `source_cycle`), looked up by the two directory
  /// names it stores, so the link survives two sessions sharing a second.
  RecordedCycleRef? bySessionAndCycle(String sessionName, String cycleName) {
    for (final cycle in bySession[sessionName] ?? const <RecordedCycleRef>[]) {
      if (cycle.cycleName == cycleName) return cycle;
    }
    return null;
  }

  /// The cycle judged immediately before [ref] IN THE SAME SESSION, or null
  /// at the session's first cycle. Never crosses a session boundary: the
  /// cycle before the first one of a session belongs to a different
  /// recording, minutes or hours earlier, and is not "the previous cycle" in
  /// any sense the operator means.
  RecordedCycleRef? previousOf(RecordedCycleRef ref) => _neighbour(ref, -1);

  /// The cycle judged immediately after [ref] in the same session, or null at
  /// the session's last cycle.
  RecordedCycleRef? nextOf(RecordedCycleRef ref) => _neighbour(ref, 1);

  RecordedCycleRef? _neighbour(RecordedCycleRef ref, int step) {
    final cycles = bySession[ref.sessionName];
    if (cycles == null) return null;
    final at = cycles.indexWhere((c) => c.cycleName == ref.cycleName);
    if (at < 0) return null;
    final target = at + step;
    if (target < 0 || target >= cycles.length) return null;
    return cycles[target];
  }
}

/// One stored cycle's contents: what the review surface renders and what a
/// flag made from that recording copies.
///
/// Read tolerantly on purpose: the audio is the part the
/// operator came for, so a missing or malformed `snapshot.json` costs the
/// verdict fields and falls back to the window end the directory name
/// states, rather than making the cycle unopenable. Same posture
/// `NuiReader` takes toward a bundle's snapshot.
class RecordedCycle {
  final RecordedCycleRef ref;

  /// Judged window bounds, UTC. On an unreadable snapshot both fall back to
  /// the directory name's stamp, which makes the window zero-length and
  /// says so honestly rather than inventing a length from the settings.
  final DateTime windowStart;
  final DateTime windowEnd;

  /// One of [SessionRecorder]'s `outcome*` constants, from the directory
  /// name, never from the snapshot, because the name is always there.
  final String outcome;

  final Duration? detectedSpeech;
  final String? gateReason;

  /// RMS level of the judged window in dBFS, or null when not recorded.
  final double? rmsDbfs;
  final bool? difficulty;

  /// The microphone label the cycle was recorded with, or null for a cycle
  /// stored before it was recorded.
  final String? mic;

  /// The LIVE model's transcript for this cycle, verbatim and headerless.
  /// Empty for a cycle that never ran transcription.
  final String transcript;

  /// The review model's transcript made after the fact from the saved audio,
  /// without its header line; null until one was
  /// made.
  final String? reviewTranscript;

  /// `<model>-<quantization>` label from the review transcript's header, or
  /// null when there is none.
  final String? reviewModel;

  /// How long the review transcript's run took to decode, in milliseconds,
  /// or null when its header does not say.
  final int? reviewDecodeMs;

  /// The Turbo model's transcript, headerless, from its own file; null until
  /// one was made. A cycle stored before the file existed may hold the Turbo
  /// run in the review file, which is returned here then (and
  /// [reviewTranscript] is null).
  final String? turboTranscript;

  /// `<model>-<quantization>` label from the Turbo transcript's header.
  final String? turboModel;

  /// Decode time of the Turbo run in milliseconds, or null when unknown.
  final int? turboDecodeMs;

  /// How long the live model took on this cycle, in milliseconds (the
  /// snapshot's `stt_ms`), or null when not recorded.
  final int? liveSttMs;

  /// Name of the live model (the snapshot's `stt_model`), or null.
  final String? liveModel;

  /// Absolute path of the cycle's audio file, inside the cycle directory.
  /// Read in place and never copied, exactly like a bundle's audio; the one
  /// exception is a flag made from this cycle, which copies the whole file
  /// into its own bundle.
  final String audioPath;

  /// One of [EncodeResult.formatAac] / [EncodeResult.formatWav].
  final String audioFormat;

  const RecordedCycle({
    required this.ref,
    required this.windowStart,
    required this.windowEnd,
    required this.outcome,
    required this.detectedSpeech,
    required this.gateReason,
    this.rmsDbfs,
    required this.difficulty,
    this.mic,
    required this.transcript,
    this.reviewTranscript,
    this.reviewModel,
    this.reviewDecodeMs,
    this.turboTranscript,
    this.turboModel,
    this.turboDecodeMs,
    this.liveSttMs,
    this.liveModel,
    required this.audioPath,
    required this.audioFormat,
  });

  /// The after-the-fact transcript's file in the cycle directory, its first
  /// line a header.
  static const String reviewTranscriptName = 'review_transcript.txt';

  /// The Turbo transcript's file in the cycle directory, beside the review
  /// transcript.
  static const String turboTranscriptName = 'transcript_turbo.txt';

  /// Length of the judged window. Zero when the snapshot was unreadable
  /// (see [windowStart]).
  Duration get windowLength => windowEnd.difference(windowStart);

  /// Reads [ref]'s directory. Throws only when the directory itself is gone;
  /// every other defect degrades to a missing field.
  static Future<RecordedCycle> read(RecordedCycleRef ref) async {
    final dir = Directory(ref.dirPath);
    if (!await dir.exists()) {
      throw StateError('recorded cycle not found: ${ref.cycleName}');
    }

    Map<String, Object?> snapshot = const {};
    try {
      final decoded =
          jsonDecode(await File('${ref.dirPath}/snapshot.json').readAsString());
      if (decoded is Map<String, Object?>) snapshot = decoded;
    } catch (e) {
      debugPrint('RecordedCycle: unreadable snapshot in ${ref.cycleName}: $e');
    }

    final windowEnd =
        _utcOf(snapshot['window_end']) ?? ref.windowEndFromName;
    final windowStart = _utcOf(snapshot['window_start']) ?? windowEnd;

    var transcript = '';
    try {
      final file = File('${ref.dirPath}/transcript.txt');
      if (await file.exists()) transcript = await file.readAsString();
    } catch (e) {
      debugPrint('RecordedCycle: unreadable transcript in ${ref.cycleName}: '
          '$e');
    }

    String? reviewTranscript;
    String? reviewModel;
    int? reviewMs;
    try {
      final file = File('${ref.dirPath}/$reviewTranscriptName');
      if (await file.exists()) {
        final raw = await file.readAsString();
        reviewModel = transcriptModelOf(raw);
        reviewMs = transcriptDecodeMsOf(raw);
        final lines = raw.split('\n');
        reviewTranscript = lines.skip(1).join('\n').trim();
      }
    } catch (e) {
      debugPrint('RecordedCycle: unreadable review transcript in '
          '${ref.cycleName}: $e');
    }

    String? turboTranscript;
    String? turboModel;
    int? turboMs;
    try {
      final file = File('${ref.dirPath}/$turboTranscriptName');
      if (await file.exists()) {
        final raw = await file.readAsString();
        turboModel = transcriptModelOf(raw);
        turboMs = transcriptDecodeMsOf(raw);
        turboTranscript = raw.split('\n').skip(1).join('\n').trim();
      }
    } catch (e) {
      debugPrint('RecordedCycle: unreadable turbo transcript in '
          '${ref.cycleName}: $e');
    }
    // Legacy: a Turbo run used to replace the review file.
    if (turboTranscript == null &&
        reviewTranscript != null &&
        isTurboTranscriptModel(reviewModel)) {
      turboTranscript = reviewTranscript;
      turboModel = reviewModel;
      turboMs = reviewMs;
      reviewTranscript = null;
      reviewModel = null;
      reviewMs = null;
    }

    final speechMs = snapshot['speech_ms'];
    final difficulty = snapshot['difficulty'];
    final gateReason = snapshot['gate_reason'];
    final sttMs = snapshot['stt_ms'];

    return RecordedCycle(
      ref: ref,
      windowStart: windowStart,
      windowEnd: windowEnd,
      outcome: ref.outcome,
      detectedSpeech:
          speechMs is num ? Duration(milliseconds: speechMs.round()) : null,
      gateReason: gateReason is String && gateReason.isNotEmpty
          ? gateReason
          : null,
      rmsDbfs: snapshotRmsDbfs(snapshot),
      difficulty: difficulty is bool ? difficulty : null,
      mic: snapshotMic(snapshot),
      transcript: transcript,
      reviewTranscript: reviewTranscript,
      reviewModel: reviewModel,
      reviewDecodeMs: reviewMs,
      turboTranscript: turboTranscript,
      turboModel: turboModel,
      turboDecodeMs: turboMs,
      liveSttMs: sttMs is num ? sttMs.round() : null,
      liveModel: snapshot['stt_model'] is String
          ? snapshot['stt_model'] as String
          : null,
      audioPath: await _resolveAudioPath(ref.dirPath, snapshot),
      audioFormat: await _resolveAudioFormat(ref.dirPath, snapshot),
    );
  }

  static DateTime? _utcOf(Object? raw) {
    if (raw is! String) return null;
    return DateTime.tryParse(raw)?.toUtc();
  }

  /// Prefers the format the snapshot records, probing the directory when it
  /// does not say, the same fallback [NuiReader] applies to a bundle.
  static Future<String> _resolveAudioFormat(
      String dirPath, Map<String, Object?> snapshot) async {
    final format = snapshot['audio_format'];
    if (format == EncodeResult.formatWav) return EncodeResult.formatWav;
    if (format == EncodeResult.formatAac) return EncodeResult.formatAac;
    return await File('$dirPath/audio.m4a').exists()
        ? EncodeResult.formatAac
        : EncodeResult.formatWav;
  }

  static Future<String> _resolveAudioPath(
      String dirPath, Map<String, Object?> snapshot) async {
    final format = await _resolveAudioFormat(dirPath, snapshot);
    return format == EncodeResult.formatWav
        ? '$dirPath/audio.wav'
        : '$dirPath/audio.m4a';
  }
}

/// Stores every judged detection cycle of a capture session, so a test
/// session can be reviewed afterwards including the cycles on which nothing
/// fired.
///
/// This is the app's second audio writer and the only one that writes without
/// a trigger, so its whole contract is stated here:
///
/// * Production records judged cycles for review. The test-session recording
///   setting controls whether cleanup retains them after processing.
/// * **One tree.** Everything lands under `<appSupport>/sessions/`, beside
///   `incidents/` and inside the same sandbox. Layout:
///   `sessions/<session start UTC>/<window end UTC>-<outcome>/` holding
///   `audio.m4a` (or `audio.wav` on the encoder fallback), `transcript.txt`
///   and `snapshot.json`.
/// * **Capped.** [beginSession] prunes oldest-first to [maxSessions]. Pruning
///   happens when a session begins and never mid-session, so a long session
///   cannot delete its own beginning.
/// * **Never in the way.** Every mutating call queues onto a serial chain and
///   returns without waiting for the write, and every error is caught and
///   logged. A recording failure degrades to a missing cycle in the corpus,
///   never to a failed detection cycle.
///
/// This writer stores sessions under the app support directory.
class SessionRecorder {
  /// Root directory name under app support. Distinct from `incidents/` so the
  /// privacy suite's allowlists can name the two trees separately.
  static const String sessionsDirName = 'sessions';

  /// Assembly area, outside [sessionsDirName], so a session directory never
  /// presents a half-written cycle (same convention as `NuiWriter`).
  static const String tmpDirName = 'sessions_tmp';

  /// `snapshot.json`'s `schema_version`. Starts at 1 and is INDEPENDENT of
  /// the NUI bundle's schema: the two files describe different things (this
  /// one has no SNR series and no bundle-relative marked window), so a change
  /// to one must never force a migration of the other.
  static const int schemaVersion = 1;

  /// The cycle held too little speech to be worth transcribing.
  static const String outcomeSpeechGated = 'speech_gated';

  /// The reliability gate judged the transcript a decoder failure, so no
  /// classifier ran.
  static const String outcomeTranscriptUnreliable = 'transcript_unreliable';

  /// Classified, and not trouble.
  static const String outcomeClean = 'clean';

  /// Classified as trouble, but no bundle was written, normally because the
  /// judged audio had already left the rolling buffer. Kept distinct from
  /// [outcomeFired] because a reviewer chasing a missing bundle needs to see
  /// which of the two happened.
  static const String outcomeDifficult = 'difficult';

  /// Classified as trouble and a bundle was written.
  static const String outcomeFired = 'fired';

  final Future<Directory> Function() _supportDirResolver;
  final SnippetEncoder _encoder;

  /// Sessions retained, oldest pruned first when a new one begins.
  final int maxSessions;

  /// The session directory currently open, or null before the first
  /// [beginSession] and after [deleteAll]. [recordCycle] is a no-op while it
  /// is null, so a cycle that somehow runs outside a session writes nothing
  /// rather than inventing a session to hold it.
  String? _sessionName;

  /// Serial chain tail, so two cycle writes can never share the temp root.
  /// Per-instance rather than static (unlike `NuiWriter`'s): the engine owns
  /// the one recorder that writes, and Settings only reads and deletes.
  Future<void> _tail = Future.value();

  SessionRecorder({
    Future<Directory> Function()? supportDirResolver,
    SnippetEncoder? encoder,
    this.maxSessions = 3,
  })  : _supportDirResolver =
            supportDirResolver ?? getApplicationSupportDirectory,
        _encoder = encoder ?? AacMethodChannelEncoder();

  /// Directory name for an instant: `yyyyMMdd'T'HHmmss'Z'`, the same shape
  /// NUI bundle names use, so both trees sort lexicographically by time.
  static String stamp(DateTime instant) {
    final utc = instant.toUtc();
    String two(int v) => v.toString().padLeft(2, '0');
    return '${utc.year.toString().padLeft(4, '0')}${two(utc.month)}'
        '${two(utc.day)}T${two(utc.hour)}${two(utc.minute)}'
        '${two(utc.second)}Z';
  }

  /// Inverse of [stamp]: the UTC instant a `yyyyMMdd'T'HHmmss'Z'` stamp
  /// names. The directory name is a fixed-width BASIC ISO-8601 stamp, which
  /// `DateTime.parse` does not accept, so this is a substring parse. Shared
  /// with everything that reads such a stamp back (a cycle directory, a
  /// bundle directory's leading 16 characters), so the parse lives once.
  static DateTime instantOf(String stamp) => DateTime.utc(
        int.parse(stamp.substring(0, 4)),
        int.parse(stamp.substring(4, 6)),
        int.parse(stamp.substring(6, 8)),
        int.parse(stamp.substring(9, 11)),
        int.parse(stamp.substring(11, 13)),
        int.parse(stamp.substring(13, 15)),
      );

  /// Length of a stamp, and therefore of the leading stamp of a cycle or
  /// bundle directory name: `yyyyMMddTHHmmssZ`.
  static const int stampLength = 16;

  Future<Directory> _sessionsRoot() async {
    final support = await _supportDirResolver();
    return Directory('${support.path}/$sessionsDirName');
  }

  Future<Directory> _tmpRoot() async {
    final support = await _supportDirResolver();
    return Directory('${support.path}/$tmpDirName');
  }

  /// Queues [work] behind everything already queued and swallows its errors,
  /// or with [rethrowErrors] hands them to the caller.
  ///
  /// The tail is swapped in synchronously, so ordering follows call order
  /// rather than scheduling luck, and it is advanced through a [Completer] so
  /// one failed write still lets the next one run.
  Future<void> _queue(String what, Future<void> Function() work,
      {bool rethrowErrors = false}) {
    final previous = _tail;
    final completer = Completer<void>();
    _tail = completer.future;
    return previous.then((_) async {
      try {
        await work();
      } catch (e, s) {
        // A recording failure is a hole in the corpus, never an
        // exception in the detection cycle.
        debugPrint('SessionRecorder: $what failed: $e\n$s');
        if (rethrowErrors) rethrow;
      }
    }).whenComplete(completer.complete);
  }

  /// Waits for everything queued so far. For tests and for a caller that
  /// genuinely needs the tree settled (Settings, before reporting a summary);
  /// the detection cycle never calls it.
  Future<void> drain() => _tail;

  /// Opens a session directory named by [startUtc] and prunes older sessions
  /// down to [maxSessions].
  Future<void> beginSession(DateTime startUtc) {
    final name = stamp(startUtc);
    _sessionName = name;
    return _queue('beginSession', () async {
      final root = await _sessionsRoot();
      await Directory('${root.path}/$name').create(recursive: true);
      await _pruneLocked(root);
    });
  }

  /// Deletes oldest-first until at most [maxSessions] remain. Names are the
  /// UTC stamp, so lexicographic order is chronological order.
  Future<void> _pruneLocked(Directory root) async {
    final names = root
        .listSync()
        .whereType<Directory>()
        .map((d) => d.path.split(Platform.pathSeparator).last)
        .toList()
      ..sort();
    if (names.length <= maxSessions) return;
    for (final name in names.take(names.length - maxSessions)) {
      final dir = Directory('${root.path}/$name');
      if (await dir.exists()) await dir.delete(recursive: true);
    }
  }

  /// Records one judged cycle. Returns as soon as the write is queued: the
  /// encode and the three file writes happen behind the detection cycle, not
  /// inside it.
  ///
  /// [outcome] is one of the `outcome*` constants and lands in the directory
  /// name, which is what makes a session sortable with nothing but `ls`.
  /// [rawTranscript] is what the LIVE model produced, verbatim: empty for a
  /// gated cycle, which is the true record of a cycle that never transcribed.
  /// [isFinal] marks the cycle `DetectionEngine.stop()` judged over the audio
  /// left since the last judged window; it lands in the snapshot as `final`,
  /// false for every other cycle.
  Future<void> recordCycle({
    required AudioSnippet snippet,
    required DateTime windowStart,
    required DateTime windowEnd,
    required String outcome,
    Duration? detectedSpeech,
    String? gateReason,
    String rawTranscript = '',
    Map<String, Object?>? decision,
    double? rmsDbfs,
    bool? difficulty,
    bool isFinal = false,
    String? mic,
    int? sttMs,
    String? sttModel,
  }) {
    final session = _sessionName;
    if (session == null) return Future.value();
    final cycleName = '${stamp(windowEnd)}-$outcome';
    return _queue('recordCycle $cycleName', () async {
      final root = await _sessionsRoot();
      final sessionDir = Directory('${root.path}/$session');
      if (!await sessionDir.exists()) {
        await sessionDir.create(recursive: true);
      }
      final tmpRoot = await _tmpRoot();
      final tmpDir = Directory('${tmpRoot.path}/$cycleName');
      if (await tmpDir.exists()) await tmpDir.delete(recursive: true);
      await tmpDir.create(recursive: true);
      try {
        final encoded = await _encoder.encodeToFile(
          samples: snippet.samples,
          sampleRateHz: snippet.sampleRateHz,
          outPathWithoutExtension: '${tmpDir.path}/audio',
        );
        await File('${tmpDir.path}/transcript.txt')
            .writeAsString(rawTranscript, flush: true);
        await File('${tmpDir.path}/snapshot.json').writeAsString(
          const JsonEncoder.withIndent('  ').convert(<String, Object?>{
            'schema_version': schemaVersion,
            'window_start': windowStart.toUtc().toIso8601String(),
            'window_end': windowEnd.toUtc().toIso8601String(),
            'speech_ms': detectedSpeech?.inMilliseconds,
            'outcome': outcome,
            'gate_reason': gateReason,
            'decision': decision,
            if (rmsDbfs != null) 'rms_dbfs': rmsDbfs,
            'difficulty': difficulty,
            'words': _wordCount(rawTranscript),
            'audio_format': encoded.format,
            'final': isFinal,
            if (mic != null) 'mic': mic,
            if (sttMs != null) 'stt_ms': sttMs,
            if (sttModel != null) 'stt_model': sttModel,
          }),
          flush: true,
        );
        final finalDir = Directory('${sessionDir.path}/$cycleName');
        if (await finalDir.exists()) await finalDir.delete(recursive: true);
        await tmpDir.rename(finalDir.path);
      } finally {
        // Nothing partially written is ever left where a reviewer or a pull
        // script would find it.
        if (await tmpDir.exists()) await tmpDir.delete(recursive: true);
        if (await tmpRoot.exists() &&
            tmpRoot.listSync().isEmpty) {
          await tmpRoot.delete();
        }
      }
    });
  }

  static int _wordCount(String text) =>
      text.trim().isEmpty ? 0 : text.trim().split(RegExp(r'\s+')).length;

  /// Every stored cycle, keyed by its window-end stamp and ordered within
  /// its session.
  ///
  /// Names only: two directory listings per session, no file opened, so the
  /// History screen builds this ONCE per load and answers "does this event
  /// have a recording" from memory rather than probing the filesystem per
  /// row. An analysis event's timestamp is its cycle's judged window end,
  /// so its key is `stamp(DateTime.fromMillisecondsSinceEpoch(ts,
  /// isUtc: true))`.
  ///
  /// Sessions are visited oldest-first and a later one overwrites an earlier
  /// entry, so a stamp two sessions somehow share resolves to the newer
  /// recording. Anything not matching the session or cycle
  /// naming pattern is ignored, the same tolerance `NuiWriter` shows toward
  /// foreign entries in `incidents/`.
  ///
  /// Read-only, and deliberately NOT queued behind [_queue]: it never
  /// mutates the tree, and a reader that waited on a session's write chain
  /// would stall a UI behind a live capture.
  Future<SessionCycleIndex> indexCycles() async {
    final byStamp = <String, RecordedCycleRef>{};
    final bySession = <String, List<RecordedCycleRef>>{};
    try {
      final root = await _sessionsRoot();
      if (!await root.exists()) return SessionCycleIndex.empty;
      final sessions = root
          .listSync()
          .whereType<Directory>()
          .map((d) => d.path.split(Platform.pathSeparator).last)
          .where(_sessionNamePattern.hasMatch)
          .toList()
        ..sort();
      for (final session in sessions) {
        final sessionDir = Directory('${root.path}/$session');
        final cycles = <RecordedCycleRef>[];
        for (final entity in sessionDir.listSync()) {
          if (entity is! Directory) continue;
          final cycleName = entity.path.split(Platform.pathSeparator).last;
          final match = _cycleNamePattern.firstMatch(cycleName);
          if (match == null) continue;
          cycles.add(RecordedCycleRef(
            sessionName: session,
            cycleName: cycleName,
            stamp: match.group(1)!,
            outcome: match.group(2)!,
            dirPath: entity.path,
          ));
        }
        if (cycles.isEmpty) continue;
        // Window order inside the session. The stamp is a fixed-width UTC
        // stamp, so sorting the names IS sorting by time, and the outcome
        // suffix only ever breaks a tie between two names that already share
        // a second.
        cycles.sort((a, b) => a.cycleName.compareTo(b.cycleName));
        bySession[session] = cycles;
        for (final cycle in cycles) {
          byStamp[cycle.stamp] = cycle;
        }
      }
    } catch (e) {
      // Same posture as [summary]: a broken tree costs the index, never the
      // screen that asked for it.
      debugPrint('SessionRecorder: indexCycles failed: $e');
    }
    return SessionCycleIndex(byStamp: byStamp, bySession: bySession);
  }

  /// How many sessions are stored and how many bytes they occupy.
  Future<SessionsSummary> summary() async {
    try {
      final root = await _sessionsRoot();
      if (!await root.exists()) {
        return const SessionsSummary(sessionCount: 0, bytes: 0);
      }
      // Synchronous walk on purpose: the tree is a few hundred small files
      // and the caller is a settings screen, so the cost is irrelevant, while
      // an async stream here would leave the summary pending across a widget
      // test's fake-async boundary and report zero.
      var bytes = 0;
      for (final entity in root.listSync(recursive: true)) {
        if (entity is File) bytes += entity.lengthSync();
      }
      final count = root.listSync().whereType<Directory>().length;
      return SessionsSummary(sessionCount: count, bytes: bytes);
    } catch (e) {
      debugPrint('SessionRecorder: summary failed: $e');
      return const SessionsSummary(sessionCount: 0, bytes: 0);
    }
  }

  /// Age threshold for cleanup when test-session recording is off. Cleanup
  /// runs at startup and after review passes; it can be delayed or fail.
  static const Duration cycleAudioMaxAge = Duration(minutes: 360);

  /// Deletes the directories of [cycles] (audio, snapshot and transcript),
  /// and a session directory left empty. History keeps its rows, which come
  /// from the analysis store; a row whose recording is gone simply has no
  /// recording to open. Returns how many cycles were removed. Never throws.
  Future<int> deleteCycles(Iterable<RecordedCycleRef> cycles) async {
    var removed = 0;
    await _queue('deleteCycles', () async {
      final sessions = <String>{};
      for (final cycle in cycles) {
        final dir = Directory(cycle.dirPath);
        if (await dir.exists()) {
          await dir.delete(recursive: true);
          removed++;
        }
        sessions.add(dir.parent.path);
      }
      for (final path in sessions) {
        final dir = Directory(path);
        if (await dir.exists() && dir.listSync().isEmpty) await dir.delete();
      }
    });
    return removed;
  }

  /// Deletes every stored cycle whose window ended more than [maxAge] before
  /// [now] ([cycleAudioMaxAge] by default). The caller must not run it while a
  /// session is being captured. Returns how many were removed.
  Future<int> deleteCyclesOlderThan({
    Duration maxAge = cycleAudioMaxAge,
    DateTime? now,
  }) async {
    final cutoff = (now ?? DateTime.now()).toUtc().subtract(maxAge);
    final index = await indexCycles();
    return deleteCycles([
      for (final cycles in index.bySession.values)
        for (final c in cycles)
          if (c.windowEndFromName.isBefore(cutoff)) c,
    ]);
  }

  /// Deletes every stored session and the assembly area. The one action the
  /// Settings surface offers: the choice a reviewer makes is
  /// "keep these" or "I am done".
  Future<void> deleteAll() {
    _sessionName = null;
    // A failed delete reaches the caller, so "Delete all data" does not
    // report success.
    return _queue('deleteAll', () async {
      final root = await _sessionsRoot();
      if (await root.exists()) await root.delete(recursive: true);
      final tmpRoot = await _tmpRoot();
      if (await tmpRoot.exists()) await tmpRoot.delete(recursive: true);
    }, rethrowErrors: true);
  }
}
