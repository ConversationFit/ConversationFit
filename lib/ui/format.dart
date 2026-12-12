import 'package:flutter/material.dart';

import '../features/analysis/noise_level.dart';
import '../features/nuis/nui_severity.dart';

String _two(int v) => v.toString().padLeft(2, '0');

String _clock(DateTime l, {bool seconds = false}) =>
    '${_two(l.hour)}:${_two(l.minute)}${seconds ? ':${_two(l.second)}' : ''}';

String _date(DateTime l) => '${l.year}-${_two(l.month)}-${_two(l.day)}';

/// [t] as local YYYY-MM-DD HH:mm, with optional :ss when [seconds] is true.
/// [now] is not used.
String formatRelativeStamp(DateTime t, {bool seconds = false, DateTime? now}) {
  final l = t.toLocal();
  return '${_date(l)} ${_clock(l, seconds: seconds)}';
}

/// [t] as local YYYY-MM-DD HH:mm in 24-hour time.
String formatDayStamp(DateTime t) {
  final l = t.toLocal();
  return '${_date(l)} ${_clock(l)}';
}

/// Whether [t] falls on the local day of [now].
bool isToday(DateTime t, {DateTime? now}) {
  final l = t.toLocal();
  final n = (now ?? DateTime.now()).toLocal();
  return l.year == n.year && l.month == n.month && l.day == n.day;
}

/// The local day of [t] as YYYY-MM-DD. [now] is not used.
String formatDay(DateTime t, {DateTime? now}) => _date(t.toLocal());

/// What a failed load shows: one plain line, never the exception, which the
/// caller logs. With [onRetry] the line is pull-to-refresh.
class LoadErrorView extends StatelessWidget {
  final Future<void> Function()? onRetry;

  const LoadErrorView({super.key, this.onRetry});

  @override
  Widget build(BuildContext context) {
    final retry = onRetry;
    if (retry == null) {
      return const Center(
        child: Text('Could not load your data.', key: Key('load-error')),
      );
    }
    return RefreshIndicator(
      onRefresh: retry,
      child: ListView(
        children: const [
          Padding(
            padding: EdgeInsets.all(24),
            child: Text('Could not load your data. Pull to retry.',
                key: Key('load-error')),
          ),
        ],
      ),
    );
  }
}

/// What a surface shows while it loads: a centred
/// spinner with "Loading…" under it, on every surface.
class LoadingView extends StatelessWidget {
  const LoadingView({super.key});

  @override
  Widget build(BuildContext context) {
    return const Center(
      key: Key('loading-view'),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          CircularProgressIndicator(),
          SizedBox(height: 12),
          Text('Loading…'),
        ],
      ),
    );
  }
}

/// A noise level as the NUI surfaces word it: the
/// level only, no place, since no environment is known; "Loud noise", not
/// "Loud", which could read as the voice.
String noiseLevelLabel(NoiseLevel level) => switch (level) {
      NoiseLevel.quiet => 'Quiet',
      NoiseLevel.moderate => 'Some noise',
      NoiseLevel.loud => 'Loud noise',
    };

/// A severity as the NUI surfaces word it, so it reads without a label.
String severityLabel(NuiSeverity severity) => switch (severity) {
      NuiSeverity.low => 'A bit hard to follow',
      NuiSeverity.medium => 'Hard to follow',
      NuiSeverity.high => 'Very hard to follow',
    };

/// A severity in the NUIs list's short words, so a row's subtitle fits one
/// line; the review keeps [severityLabel].
String severityShortLabel(NuiSeverity severity) => switch (severity) {
      NuiSeverity.low => 'A bit hard',
      NuiSeverity.medium => 'Hard',
      NuiSeverity.high => 'Very hard',
    };

/// The parts that are present, joined the one way every surface joins them.
String joinParts(Iterable<String?> parts) =>
    parts.whereType<String>().join(' · ');
