import 'package:flutter/material.dart';

import '../features/analysis/band_snr.dart';
import 'eq_curve.dart';

/// Simulated hearing-aid adjustment: per-band gain sliders
/// seeded from the deficit profile. "Apply simulation" animates the EQ
/// overlay as a proof of concept for later device integration.
class HaSimulation extends StatefulWidget {
  final List<double> avgFreqSummaryDb;
  const HaSimulation({super.key, required this.avgFreqSummaryDb});

  @override
  State<HaSimulation> createState() => _HaSimulationState();
}

class _HaSimulationState extends State<HaSimulation> {
  late final List<double> _gains =
      EqCurveMockup.suggestedGainDb(widget.avgFreqSummaryDb);
  List<double>? _applied;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('Hearing-aid adjustment simulation',
            style: Theme.of(context).textTheme.titleSmall),
        EqCurveMockup(
          avgFreqSummaryDb: widget.avgFreqSummaryDb,
          simulatedGainDb: _applied,
        ),
        for (var b = 0; b < 8; b++)
          Row(children: [
            SizedBox(
              width: 88,
              child: Text(
                '${deficitBandEdgesHz[b].round()}–'
                '${deficitBandEdgesHz[b + 1].round()} Hz',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ),
            Expanded(
              child: Slider(
                min: -12,
                max: 12,
                value: _gains[b],
                label: '${_gains[b].toStringAsFixed(1)} dB',
                onChanged: (v) => setState(() => _gains[b] = v),
              ),
            ),
          ]),
        FilledButton.icon(
          icon: const Icon(Icons.play_arrow),
          label: const Text('Apply simulation'),
          onPressed: () =>
              setState(() => _applied = List<double>.from(_gains)),
        ),
      ],
    );
  }
}
