import 'dart:async';

import 'package:flutter/material.dart';

import '../detection_engine.dart';
import '../features/audio_capture/ring_buffer.dart';
import '../features/nuis/buffer_replay_player.dart';

/// Replay review surface: the production screen's flag
/// button (`_onFlagPressed`, main.dart) opens this to let the user listen
/// to the frozen snapshot, scrub to the moment it happened, and confirm.
///
/// [engine.beginFlagReview] is called synchronously, before anything is
/// shown: a null session (capture isn't running, or the wired recorder
/// can't span-read) means there is nothing to review, so a SnackBar is
/// shown and the sheet never opens.
///
/// [playerFactory] is a test seam — defaults to
/// [JustAudioBufferReplayPlayer.new]; widget tests inject
/// [StubBufferReplayPlayer.new], since the real player would hit a
/// platform audio-session channel the widget-test harness doesn't have.
Future<void> showManualFlagSheet(
  BuildContext context,
  DetectionEngine engine, {
  BufferReplayPlayer Function()? playerFactory,
}) async {
  final session = engine.beginFlagReview();
  if (session == null) {
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('Turn on recording first.')),
    );
    return;
  }
  final buildPlayer = playerFactory ?? JustAudioBufferReplayPlayer.new;
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    builder: (_) => _FlagReviewSheet(
      engine: engine,
      session: session,
      playerFactory: buildPlayer,
    ),
  );
}

class _FlagReviewSheet extends StatefulWidget {
  final DetectionEngine engine;
  final FlagReviewSession session;
  final BufferReplayPlayer Function() playerFactory;

  const _FlagReviewSheet({
    required this.engine,
    required this.session,
    required this.playerFactory,
  });

  @override
  State<_FlagReviewSheet> createState() => _FlagReviewSheetState();
}

class _FlagReviewSheetState extends State<_FlagReviewSheet> {
  late final BufferReplayPlayer _player = widget.playerFactory();
  StreamSubscription<Duration>? _positionSub;

  /// The mark position, measured from the snapshot start — doubles as the
  /// playback position and as what [FlagReviewSession.confirmAt] would use
  /// right now. Starts at the snapshot end so one tap flags "just now".
  late Duration _position = widget.session.snapshotLength;

  bool _playing = false;
  bool _confirming = false;

  /// The ±5 s nudge step.
  /// Also the threshold [_togglePlay] uses to decide whether the mark is
  /// close enough to the snapshot end to still be the untouched "just now"
  /// default, in which case starting playback means "listen to the whole
  /// buffer from the start" rather than "play from (effectively) the end,
  /// i.e. nothing."
  static const Duration _nudgeStep = Duration(seconds: 5);

  /// just_audio position updates can land a handful of milliseconds short
  /// of the reported `duration` right at end-of-stream (device-observed,
  /// stub tests use exact equality) — treated as "reached the end" within
  /// this tolerance so playback reliably self-pauses there.
  static const Duration _endOfStreamTolerance = Duration(milliseconds: 50);

  /// True once cancel/confirm/dispose has begun tearing the session and
  /// player down. Guards every subsequent access to [widget.session] (its
  /// members throw once closed) and to [_player], so a late
  /// `positionStream` event or a stray async continuation racing the
  /// teardown can't touch either. Set synchronously as the very first
  /// action on every exit path, before any `await`.
  bool _exiting = false;

  @override
  void initState() {
    super.initState();
    _positionSub = _player.positionStream.listen((pos) {
      // `_position` is the authoritative MARK, not merely "wherever the
      // player happens to be" — a stream event only tracks it while
      // actually playing. Ignoring it otherwise matters concretely right
      // after `load()`: the real player emits an early 0:00 position
      // update before this widget's own post-load seek takes effect, and
      // applying that unconditionally would clobber the snapshot-end default.
      if (!mounted || _exiting || !_playing) return;
      final total = widget.session.snapshotLength;
      final atEnd = pos >= total - _endOfStreamTolerance;
      setState(() {
        _position = atEnd ? total : _clampToSnapshot(pos);
        // Reaching the snapshot end while playing is "done" — the mark
        // lands at the end, i.e. "just now", same as the untouched
        // default. Pausing mid-way instead just leaves the mark where
        // listening stopped.
        if (atEnd) _playing = false;
      });
      if (atEnd) unawaited(_player.pause());
    });
    unawaited(_load());
  }

  Future<void> _load() async {
    final session = widget.session;
    await _player.load(
      samples: session.snapshotSamples,
      sampleRateHz: session.sampleRateHz,
    );
    if (!mounted || _exiting) return;
    // Keep the player in sync with the default UI position (snapshot end).
    await _player.seek(_position);
  }

  Duration _clampToSnapshot(Duration d) {
    final total = widget.session.snapshotLength;
    if (d < Duration.zero) return Duration.zero;
    if (d > total) return total;
    return d;
  }

  /// The single funnel for the cancel/dismiss/dispose exit paths: pause, close
  /// the session (resumes automatic cycles, releases the frozen snapshot), then
  /// dispose the player. Confirm handles its own variant of this inline, since
  /// [FlagReviewSession.confirmAt] already closes the session itself.
  Future<void> _closeSessionAndPlayer() async {
    await _player.pause();
    await widget.session.close();
    await _player.dispose();
  }

  @override
  void dispose() {
    _positionSub?.cancel();
    if (!_exiting) {
      _exiting = true;
      unawaited(_closeSessionAndPlayer());
    }
    super.dispose();
  }

  /// Starting playback must seek first — the player otherwise starts from
  /// wherever it last was (0:00 right after load), diverging from the mark
  /// shown on the scrubber. Special case: a mark within one nudge of the
  /// snapshot end is the untouched "just now" default, where seeking to the
  /// mark itself would play nothing (there's ~nothing after it) — so that
  /// case seeks to the very start instead, giving a full listen-through
  /// pass; any other mark resumes exactly there. Reaching the snapshot end
  /// during playback self-pauses (see the `positionStream` listener).
  Future<void> _togglePlay() async {
    if (_playing) {
      setState(() => _playing = false);
      unawaited(_player.pause());
      return;
    }
    final total = widget.session.snapshotLength;
    final nearEnd = total - _position <= _nudgeStep;
    final seekTarget = nearEnd ? Duration.zero : _position;
    setState(() {
      _playing = true;
      _position = seekTarget;
    });
    await _player.seek(seekTarget);
    if (!mounted || _exiting) return;
    unawaited(_player.play());
  }

  void _seekTo(Duration position) {
    final clamped = _clampToSnapshot(position);
    setState(() => _position = clamped);
    unawaited(_player.seek(clamped));
  }

  void _nudge(Duration delta) => _seekTo(_position + delta);

  /// A failed save closes the session, so automatic cycles resume, and
  /// says so; there is no retry here, since the frozen snapshot is gone
  /// once the session closes.
  Future<void> _confirm() async {
    _exiting = true;
    setState(() => _confirming = true);
    String? bundleName;
    var failed = false;
    try {
      await _player.pause();
      bundleName = await widget.session.confirmAt(_position);
    } catch (e) {
      debugPrint('FlagReviewSheet: saving the flag failed: $e');
      failed = true;
      await widget.session.close();
    } finally {
      await _player.dispose();
    }
    if (!mounted) return;
    // Capture before popping: the sheet's own context/messenger, not the
    // caller's, so the SnackBar lands on whichever Scaffold hosted the
    // sheet even after this route is gone.
    final messenger = ScaffoldMessenger.of(context);
    Navigator.of(context).pop();
    messenger.showSnackBar(SnackBar(
      content: Text(failed
          ? 'Could not save this flag. Tap Flag NUI to try again.'
          : bundleName != null
              ? 'NUI flagged, recording saved'
              : 'NUI counted in Insights, recording not saved'),
    ));
  }

  void _cancel() => Navigator.of(context).pop();

  static String _mmss(Duration d) {
    final minutes = d.inMinutes;
    final seconds = d.inSeconds.remainder(60).abs();
    return '$minutes:${seconds.toString().padLeft(2, '0')}';
  }

  String _previewText(SpanRead span) {
    final covered = _mmss(span.coveredLength);
    final base = 'Will save $covered ending here';
    if (!span.clamped) return base;
    return '$base, only $covered of audio available before this point';
  }

  @override
  Widget build(BuildContext context) {
    // While a confirmed flag is saved, a row says so instead of a blank
    // sheet; it needs no session access.
    if (_exiting && _confirming) {
      return const Padding(
        key: Key('flag-saving'),
        padding: EdgeInsets.all(16),
        child: Row(
          children: [
            SizedBox(
              width: 20,
              height: 20,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
            SizedBox(width: 12),
            Text('Saving…'),
          ],
        ),
      );
    }
    if (_exiting) {
      // Confirm/cancel/dispose is already tearing the session and player
      // down (the pop animation keeps this widget mounted, and thus
      // rebuildable, for a few more frames) — nothing left to show, and
      // touching `widget.session` here would throw once it's closed.
      return const SizedBox.shrink();
    }
    final session = widget.session;
    final total = session.snapshotLength;
    final totalMs = total.inMilliseconds.toDouble();
    final sliderMax = totalMs > 0 ? totalMs : 1.0;
    final positionMs = totalMs > 0
        ? _position.inMilliseconds.clamp(0, total.inMilliseconds).toDouble()
        : 0.0;
    final preview = session.previewAt(_position);
    final persistenceOn = widget.engine.settings.nuiPersistenceEnabled;

    // Scrolls, so the actions stay reachable at large text and in
    // landscape.
    return SingleChildScrollView(
      padding: EdgeInsets.only(
        left: 16,
        right: 16,
        top: 16,
        bottom: 16 + MediaQuery.of(context).viewInsets.bottom,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('Flag an NUI',
              style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 8),
          const Text(
            'Move to the moment you did not understand',
            key: Key('flag-review-copy'),
          ),
          const SizedBox(height: 12),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(_mmss(_position)),
              Text(_mmss(total)),
            ],
          ),
          // Named and read in m:ss, not as a percentage.
          MergeSemantics(
            child: Semantics(
              label: 'Flag position',
              child: Slider(
                key: const Key('flag-review-scrubber'),
                value: positionMs,
                min: 0,
                max: sliderMax,
                semanticFormatterCallback: (v) =>
                    '${_mmss(Duration(milliseconds: v.round()))} of '
                    '${_mmss(total)}',
                onChanged: totalMs > 0
                    ? (v) => _seekTo(Duration(milliseconds: v.round()))
                    : null,
              ),
            ),
          ),
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              IconButton(
                key: const Key('flag-review-back5'),
                icon: const Icon(Icons.replay_5),
                tooltip: 'Back 5 s',
                onPressed: () => _nudge(-_nudgeStep),
              ),
              const SizedBox(width: 8),
              IconButton(
                key: const Key('flag-review-play'),
                icon: Icon(_playing ? Icons.pause : Icons.play_arrow),
                tooltip: _playing ? 'Pause' : 'Play',
                onPressed: _togglePlay,
              ),
              const SizedBox(width: 8),
              IconButton(
                key: const Key('flag-review-fwd5'),
                icon: const Icon(Icons.forward_5),
                tooltip: 'Forward 5 s',
                onPressed: () => _nudge(_nudgeStep),
              ),
            ],
          ),
          Text(_previewText(preview), key: const Key('flag-span-preview')),
          if (!persistenceOn) ...[
            const SizedBox(height: 8),
            const Text(
              'Saving recordings is off: this moment is counted in Insights '
              'but will not appear in your NUI list.',
              key: Key('flag-persistence-off-note'),
            ),
          ],
          const SizedBox(height: 16),
          OverflowBar(
            alignment: MainAxisAlignment.end,
            spacing: 8,
            overflowAlignment: OverflowBarAlignment.end,
            children: [
              TextButton(
                onPressed: _confirming ? null : _cancel,
                child: const Text('Cancel'),
              ),
              FilledButton(
                key: const Key('flag-confirm'),
                // An empty covered span (mark at the very snapshot start,
                // with no retrospect audio before it) is never a meaningful
                // save — the "0:00 ending here" trap.
                onPressed: _confirming || preview.coveredLength == Duration.zero
                    ? null
                    : _confirm,
                child: const Text('Flag at this point'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
