import 'package:flutter/material.dart';

import '../features/storage/analysis_store.dart';

/// One labelled fact: the label, its value, and an optional key for the
/// value text.
typedef Fact = ({String label, String value, Key? key});

/// A fact with no key.
Fact fact(String label, String value, {Key? key}) =>
    (label: label, value: value, key: key);

/// The value of a fact whose data does not exist yet.
const String noneYet = 'none yet';

/// Label: value rows in a two-column table, in the small body size, the
/// labels muted: dense facts, no sentences. The
/// value column wraps.
class FactTable extends StatelessWidget {
  final List<Fact> facts;

  const FactTable(this.facts, {super.key});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final valueStyle = theme.textTheme.bodySmall;
    final labelStyle =
        valueStyle?.copyWith(color: theme.colorScheme.onSurfaceVariant);
    return Table(
      columnWidths: const {
        0: IntrinsicColumnWidth(),
        1: FlexColumnWidth(),
      },
      defaultVerticalAlignment: TableCellVerticalAlignment.top,
      children: [
        for (final f in facts)
          TableRow(children: [
            Padding(
              padding: const EdgeInsets.only(right: 12, bottom: 2),
              child: Text(f.label, style: labelStyle),
            ),
            Padding(
              padding: const EdgeInsets.only(bottom: 2),
              child: Text(f.value, key: f.key, style: valueStyle),
            ),
          ]),
      ],
    );
  }
}

/// A section heading above a [FactTable], in the small title size.
class FactHeading extends StatelessWidget {
  final String text;

  const FactHeading(this.text, {super.key});

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(top: 12, bottom: 4),
        child: Text(text, style: Theme.of(context).textTheme.titleSmall),
      );
}

/// [d] as m:ss, minutes unbounded.
String mmss(Duration d) {
  final s = d.inSeconds;
  return '${s ~/ 60}:${(s % 60).toString().padLeft(2, '0')}';
}

/// One recording's cycles counted: judged
/// cycles, NUIs found by the app and flagged by the user, the two skip
/// reasons, and the newest event.
class CycleTally {
  final int cycles;
  final int found;
  final int flagged;
  final int noSpeech;
  final int unclear;
  final AnalysisEvent? last;

  const CycleTally({
    this.cycles = 0,
    this.found = 0,
    this.flagged = 0,
    this.noSpeech = 0,
    this.unclear = 0,
    this.last,
  });

  static const empty = CycleTally();

  int get nuis => found + flagged;

  factory CycleTally.of(List<AnalysisEvent> events) {
    var cycles = 0, found = 0, flagged = 0, noSpeech = 0, unclear = 0;
    for (final e in events) {
      if (e.source == EventSource.user) {
        flagged++;
        continue;
      }
      cycles++;
      if (e.difficulty) found++;
      switch (e.gateReason) {
        case GateReason.speechGated:
          noSpeech++;
        case GateReason.transcriptUnreliable:
          unclear++;
        case null:
          break;
      }
    }
    return CycleTally(
      cycles: cycles,
      found: found,
      flagged: flagged,
      noSpeech: noSpeech,
      unclear: unclear,
      last: events.isEmpty ? null : events.last,
    );
  }
}

/// The recording that ended last in this app run: how long it ran and how many
/// NUIs it found.
typedef LastRecording = ({Duration length, int nuis});

/// "1:05, 2 NUIs", "0:10, 0 NUIs", "1 NUI" for one.
String lastRecordingText(LastRecording r) =>
    '${mmss(r.length)}, ${r.nuis == 1 ? '1 NUI' : '${r.nuis} NUIs'}';
