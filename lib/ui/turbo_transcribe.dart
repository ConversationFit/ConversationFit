import 'dart:async';

import 'package:flutter/material.dart';

import '../features/nuis/nui_transcription_service.dart';
import 'facts.dart';

/// Question asked before the Turbo model is fetched for the first time.
const String turboDownloadQuestion = 'Download Turbo model (574 MB)?';

/// Progress line while a Turbo run is in progress: the measured time since
/// the run started, never an estimate.
String turboRunningLine(Duration elapsed) =>
    'Transcribing with Turbo, ${mmss(elapsed)}';

/// Shown when a Turbo run fails, whatever the cause.
const String turboFailedLine = 'Turbo transcription failed. Try again.';

/// Progress line while the Turbo model downloads.
String turboDownloadLine(int received, int? total) {
  final mb = (received / 1000000).round();
  if (total == null || total <= 0) return 'Downloading Turbo model, $mb MB';
  return 'Downloading Turbo model, ${(received * 100 ~/ total)}%';
}

/// Whether a Turbo run may start: true when the model is already on the
/// device, else true only after the operator accepts the download question.
/// A failure to look is reported as not staged, which asks the question.
Future<bool> confirmTurboRun(
    BuildContext context, NuiTranscriptionService service) async {
  var staged = false;
  try {
    staged = await service.isTurboModelStaged();
  } catch (_) {}
  if (staged) return true;
  if (!context.mounted) return false;
  final accepted = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      key: const Key('turbo-download-dialog'),
      title: const Text(turboDownloadQuestion),
      actions: [
        TextButton(
          key: const Key('turbo-download-cancel'),
          onPressed: () => Navigator.of(ctx).pop(false),
          child: const Text('Cancel'),
        ),
        FilledButton(
          key: const Key('turbo-download-confirm'),
          onPressed: () => Navigator.of(ctx).pop(true),
          child: const Text('Download'),
        ),
      ],
    ),
  );
  return accepted ?? false;
}

/// The "Transcribe with Turbo" button, or while [busy] its progress line,
/// and the short error of the last failed run. [progress] is a download
/// line when there is one; otherwise the line shows the elapsed time of the
/// run, ticking each second.
class TurboTranscribeRow extends StatefulWidget {
  final bool busy;
  final String? progress;
  final String? error;
  final VoidCallback onPressed;

  const TurboTranscribeRow({
    super.key,
    required this.busy,
    required this.progress,
    required this.error,
    required this.onPressed,
  });

  @override
  State<TurboTranscribeRow> createState() => _TurboTranscribeRowState();
}

class _TurboTranscribeRowState extends State<TurboTranscribeRow> {
  final Stopwatch _watch = Stopwatch();
  Timer? _ticker;

  @override
  void initState() {
    super.initState();
    if (widget.busy) _startTicking();
  }

  @override
  void didUpdateWidget(TurboTranscribeRow old) {
    super.didUpdateWidget(old);
    if (widget.busy && !old.busy) _startTicking();
    if (!widget.busy && old.busy) _stopTicking();
  }

  void _startTicking() {
    _watch
      ..reset()
      ..start();
    _ticker?.cancel();
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() {});
    });
  }

  void _stopTicking() {
    _ticker?.cancel();
    _ticker = null;
    _watch.stop();
  }

  @override
  void dispose() {
    _ticker?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (widget.busy)
          Row(
            children: [
              const SizedBox(
                width: 16,
                height: 16,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                    widget.progress ?? turboRunningLine(_watch.elapsed),
                    key: const Key('turbo-progress')),
              ),
            ],
          )
        else
          TextButton.icon(
            key: const Key('turbo-transcribe'),
            style: TextButton.styleFrom(padding: EdgeInsets.zero),
            icon: const Icon(Icons.rocket_launch_outlined, size: 18),
            label: const Text('Transcribe with Turbo'),
            onPressed: widget.onPressed,
          ),
        if (widget.error case final message?)
          Text(message,
              key: const Key('turbo-error'),
              style: TextStyle(color: theme.colorScheme.error)),
      ],
    );
  }
}
