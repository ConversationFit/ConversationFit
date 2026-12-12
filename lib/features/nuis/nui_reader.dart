import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

import '../analysis/noise_level.dart';
import 'nui_severity.dart';
import 'nui_writer.dart';
import 'snippet_encoder.dart';
import 'transcript_format.dart';

/// Bare bundle directory name pattern — mirrors [NuiWriter]'s private
/// `_bundleNamePattern` (same wire contract: `nui_writer.dart` owns
/// the format, this file only reads it).
final RegExp _bundleNamePattern =
    RegExp(r'^\d{8}T\d{6}Z(?:-\d+)?-(autodetected|manualflag)$');

/// One row of the NUI list (NUI-capture spec "NUI review
/// with playback"): timestamp + trigger parsed from the bundle directory
/// name itself (always present, never depends on file contents), plus the
/// RMS level and severity read from `snapshot.json` when it's readable.
class NuiSummary {
  final String bundleName;
  final DateTime timestamp;
  final NuiTrigger trigger;

  /// RMS level of the triggering cycle in dBFS through [snapshotRmsDbfs],
  /// or null when not stored or when the snapshot is missing, unreadable or
  /// malformed. An unreadable snapshot still leaves the bundle listed (spec:
  /// tolerate it); it just loses this field.
  final double? rmsDbfs;

  /// Severity through [snapshotSeverity], or null for a bundle without one.
  final NuiSeverity? severity;

  const NuiSummary({
    required this.bundleName,
    required this.timestamp,
    required this.trigger,
    this.rmsDbfs,
    this.severity,
  });
}

/// Full detail for one NUI, read on demand (not part of the list —
/// avoids loading every transcript/snapshot just to render the list).
class NuiDetail {
  final String bundleName;

  /// Absolute path of the bundle's audio file (`audio.m4a` or `audio.wav`)
  /// — always inside `<appSupport>/incidents/<bundleName>/`. Callers (the
  /// [SnippetPlayer] seam) read this path in place; it is never copied
  /// elsewhere.
  final String audioPath;

  /// One of [EncodeResult.formatAac] / [EncodeResult.formatWav].
  final String audioFormat;

  /// Body of `transcript.txt` with its leading `#`-prefixed header line
  /// stripped — either the provisional per-cycle log lines or the
  /// full audio-transcription segment lines, whichever the bundle currently
  /// holds. The UI renders this and must NOT be shown the raw header; it
  /// reads the line stamps by [transcriptIsProvisional] instead. A
  /// legacy headerless bundle (from before transcript headers) is returned
  /// verbatim.
  final String transcriptText;

  /// Whether the bundle's `transcript.txt` is still the capture-time
  /// provisional per-cycle log rather than a transcription of the bundle's own
  /// audio. Computed from the RAW file content — the header line
  /// stripped from [transcriptText] — via `transcriptIsProvisional`: true when
  /// the file is empty/headerless or its header is `# provisional: …`; false
  /// once a review has replaced it with a `# transcribed from audio: …`
  /// transcript.
  final bool transcriptIsProvisional;

  /// `<model>-<quantization>` label from the full transcript's header, or
  /// null when the transcript is provisional or headerless.
  final String? transcriptModel;

  /// How long the run that wrote `transcript.txt` took to decode, in
  /// milliseconds, or null when its header does not say.
  final int? transcriptDecodeMs;

  /// Body of the Turbo transcript, or null when none was made. It lives in
  /// its own `transcript_turbo.txt`; a bundle written before that file
  /// existed may hold the Turbo run in `transcript.txt` itself, which is
  /// returned here too (then [transcriptModel] is the Turbo label and the
  /// UI shows the one text as the Turbo one).
  final String? turboTranscriptText;

  /// Decode time of the Turbo run in milliseconds, or null when unknown.
  final int? turboDecodeMs;

  /// Decoded `snapshot.json` document, verbatim.
  final Map<String, Object?> snapshot;

  /// The audio-relative span this bundle's trigger refers to, parsed from
  /// `snapshot.json`'s `marked_window` — or null when the bundle doesn't say.
  ///
  /// Null covers three cases the review surface treats alike, because they
  /// are alike: a pre-v2 bundle written before the field existed, a bundle
  /// whose marked window fell entirely outside its own audio, and a
  /// malformed/unparseable value. In all three the honest statement is "not
  /// recorded" — the surface never infers a window from the audio length and
  /// the current chunk-window setting, which is exactly the guess this field
  /// exists to replace.
  final MarkedWindow? markedWindow;

  const NuiDetail({
    required this.bundleName,
    required this.audioPath,
    required this.audioFormat,
    required this.transcriptText,
    required this.transcriptIsProvisional,
    this.transcriptModel,
    this.transcriptDecodeMs,
    this.turboTranscriptText,
    this.turboDecodeMs,
    required this.snapshot,
    this.markedWindow,
  });

  /// Length of the bundle's audio as written in `snapshot.json`
  /// (`span.covered_length_ms`), or null when the bundle does not say. The
  /// review shows it as the total before the player has loaded the file.
  Duration? get audioLength {
    final span = snapshot['span'];
    if (span is! Map) return null;
    final ms = span['covered_length_ms'];
    if (ms is! num || ms <= 0) return null;
    return Duration(milliseconds: ms.round());
  }
}

/// Reads the bundle tree [NuiWriter] writes — the read
/// side of `<appSupport>/incidents/<name>/`. Never writes and never
/// deletes; those stay on [NuiWriter].
class NuiReader {
  final Future<Directory> Function() _supportDirResolver;

  /// [supportDirResolver] defaults to the real app-support directory (same
  /// pattern as [NuiWriter]/`SettingsService`); host tests inject a
  /// temp-dir resolver so reads land on a fixture tree.
  NuiReader({Future<Directory> Function()? supportDirResolver})
      : _supportDirResolver =
            supportDirResolver ?? getApplicationSupportDirectory;

  Future<Directory> _nuisDir() async {
    final support = await _supportDirResolver();
    return Directory('${support.path}/${NuiWriter.nuisDirName}');
  }

  /// The Turbo transcript's file in a bundle directory, beside
  /// `transcript.txt`.
  static const String turboTranscriptName = 'transcript_turbo.txt';

  /// Lists persisted NUIs, newest first. Foreign entries (same
  /// tolerance as [NuiWriter.listBundleNames]) are ignored; a bundle
  /// whose `snapshot.json` fails to parse is still listed, with
  /// [NuiSummary.rmsDbfs] null.
  Future<List<NuiSummary>> listNuis() async {
    final dir = await _nuisDir();
    if (!await dir.exists()) return const [];
    final summaries = <NuiSummary>[];
    await for (final entry in dir.list(followLinks: false)) {
      if (entry is! Directory) continue;
      final name = entry.path.split('/').last;
      final match = _bundleNamePattern.firstMatch(name);
      if (match == null) continue;
      final stored = await _tryReadSummary(entry);
      summaries.add(NuiSummary(
        bundleName: name,
        timestamp: timestampOf(name),
        trigger: match.group(1) == 'autodetected'
            ? NuiTrigger.autodetected
            : NuiTrigger.manualflag,
        rmsDbfs: stored?.rmsDbfs,
        severity: stored?.severity,
      ));
    }
    // Bundle names sort lexicographically = chronologically (same fact
    // NuiWriter.listBundleNames relies on); reverse for newest-first.
    summaries.sort((a, b) => b.bundleName.compareTo(a.bundleName));
    return summaries;
  }

  /// Reads bundle [bundleName]'s audio path/format, transcript text, and
  /// decoded snapshot. Rejects anything not matching the bundle-name
  /// pattern before touching the filesystem (mirrors
  /// [NuiWriter.deleteBundle]'s guard against a path-escape name).
  Future<NuiDetail> readNui(String bundleName) async {
    if (!_bundleNamePattern.hasMatch(bundleName)) {
      throw ArgumentError.value(
          bundleName, 'bundleName', 'not a valid bundle name');
    }
    final nuisDir = await _nuisDir();
    final bundleDir = Directory('${nuisDir.path}/$bundleName');
    if (!await bundleDir.exists()) {
      throw StateError('NUI bundle not found: $bundleName');
    }

    final snapshot = jsonDecode(
            await File('${bundleDir.path}/snapshot.json').readAsString())
        as Map<String, Object?>;
    final rawTranscript =
        await File('${bundleDir.path}/transcript.txt').readAsString();
    final audioPath = await _resolveAudioPath(bundleDir, snapshot);

    String? turboText;
    int? turboMs;
    try {
      final file = File('${bundleDir.path}/$turboTranscriptName');
      if (await file.exists()) {
        final raw = await file.readAsString();
        turboText = _stripHeader(raw);
        turboMs = transcriptDecodeMsOf(raw);
      }
    } catch (_) {
      // An unreadable Turbo file costs only that section.
    }
    if (turboText == null &&
        isTurboTranscriptModel(transcriptModelOf(rawTranscript))) {
      turboText = _stripHeader(rawTranscript);
      turboMs = transcriptDecodeMsOf(rawTranscript);
    }

    return NuiDetail(
      bundleName: bundleName,
      audioPath: audioPath,
      audioFormat: audioPath.endsWith('.wav')
          ? EncodeResult.formatWav
          : EncodeResult.formatAac,
      transcriptText: _stripHeader(rawTranscript),
      transcriptIsProvisional: transcriptIsProvisional(rawTranscript),
      transcriptModel: transcriptModelOf(rawTranscript),
      transcriptDecodeMs: transcriptDecodeMsOf(rawTranscript),
      turboTranscriptText: turboText,
      turboDecodeMs: turboMs,
      snapshot: snapshot,
      markedWindow: parseMarkedWindow(snapshot),
    );
  }

  /// Parses `snapshot.json`'s `marked_window` object into a [MarkedWindow].
  ///
  /// Returns null for every way the value can fail to be a usable window —
  /// key absent (pre-v2 bundle), not an object, either bound missing or not
  /// a number, negative, or inverted — rather than throwing. That matches
  /// this reader's existing posture toward snapshot contents (an unreadable
  /// level costs one list column, not the bundle): a bad marker must
  /// never make an NUI unopenable, since the audio and transcript are
  /// the parts the operator actually came for.
  ///
  /// Visible for testing.
  static MarkedWindow? parseMarkedWindow(Map<String, Object?> snapshot) {
    final raw = snapshot['marked_window'];
    if (raw is! Map) return null;
    final start = raw['start_ms'];
    final end = raw['end_ms'];
    if (start is! num || end is! num) return null;
    if (start < 0 || end < start) return null;
    return MarkedWindow(
      start: Duration(milliseconds: start.round()),
      end: Duration(milliseconds: end.round()),
    );
  }

  /// Drops a single leading `#`-prefixed header line so the UI
  /// renders only the transcript body. A headerless (legacy) file is returned
  /// unchanged; a header-only file yields an empty body.
  static String _stripHeader(String content) {
    if (!content.startsWith('#')) return content;
    final newline = content.indexOf('\n');
    return newline < 0 ? '' : content.substring(newline + 1);
  }

  /// Prefers the format recorded in `snapshot.json`; falls back to probing
  /// the filesystem directly when the snapshot doesn't say (defensive —
  /// the writer always records it, but a hand-edited/corrupt snapshot
  /// shouldn't make playback unreachable).
  Future<String> _resolveAudioPath(
      Directory bundleDir, Map<String, Object?> snapshot) async {
    final format = snapshot['audio_format'];
    if (format == EncodeResult.formatWav) return '${bundleDir.path}/audio.wav';
    if (format == EncodeResult.formatAac) return '${bundleDir.path}/audio.m4a';
    final m4a = File('${bundleDir.path}/audio.m4a');
    return await m4a.exists() ? m4a.path : '${bundleDir.path}/audio.wav';
  }

  Future<({double? rmsDbfs, NuiSeverity? severity})?> _tryReadSummary(
      Directory bundleDir) async {
    try {
      final decoded =
          jsonDecode(await File('${bundleDir.path}/snapshot.json').readAsString());
      if (decoded is! Map<String, Object?>) return null;
      return (
        rmsDbfs: snapshotRmsDbfs(decoded),
        severity: snapshotSeverity(decoded),
      );
    } catch (_) {
      return null;
    }
  }

  /// The UTC instant a bundle name carries; also titles the review.
  /// Inverse of [NuiWriter]'s private `_formatTimestamp`: the bundle
  /// name's leading `yyyyMMdd'T'HHmmss'Z'` is a fixed-width UTC stamp, so
  /// this is a plain substring parse (`DateTime.parse` doesn't accept the
  /// dash/colon-free basic ISO-8601 form the writer emits).
  static DateTime timestampOf(String name) => DateTime.utc(
        int.parse(name.substring(0, 4)),
        int.parse(name.substring(4, 6)),
        int.parse(name.substring(6, 8)),
        int.parse(name.substring(9, 11)),
        int.parse(name.substring(11, 13)),
        int.parse(name.substring(13, 15)),
      );
}
