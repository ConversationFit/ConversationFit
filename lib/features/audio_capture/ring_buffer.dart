/// A fixed-capacity, in-memory circular buffer of PCM audio samples.
///
/// The buffer is RAM-only and holds the most recent
/// N samples; older samples are overwritten in place as new ones arrive.
///
/// Window bounds are 60–600 s; capacity tracks the persisted rolling-window
/// setting. RAM math at 16 kHz/16-bit
/// mono (2 B/sample): 180 s ≈ 5.8 MB, 600 s ≈ 18.75 MB — both acceptable.
class RingBuffer {
  /// Smallest accepted window. Public so a caller that DERIVES a window from
  /// several settings can clamp into the accepted range instead of throwing
  /// at capture start (see `DetectionEngine`'s buffer sizing).
  static const Duration minWindow = Duration(seconds: 60);

  /// Largest accepted window, 18.75 MB of PCM at 16 kHz mono int16.
  static const Duration maxWindow = Duration(seconds: 600);

  final int capacity;
  final int sampleRateHz;
  final List<int> _data;
  int _writeIdx = 0;
  int _filled = 0;

  RingBuffer({
    required Duration windowSize,
    required this.sampleRateHz,
  })  : capacity = _validateAndCapacity(windowSize, sampleRateHz),
        _data = List<int>.filled(
          _validateAndCapacity(windowSize, sampleRateHz),
          0,
          growable: false,
        );

  static int _validateAndCapacity(Duration windowSize, int sampleRateHz) {
    if (windowSize < minWindow || windowSize > maxWindow) {
      throw ArgumentError.value(
        windowSize,
        'windowSize',
        'must be between $minWindow and $maxWindow inclusive',
      );
    }
    if (sampleRateHz <= 0) {
      throw ArgumentError.value(
        sampleRateHz,
        'sampleRateHz',
        'must be positive',
      );
    }
    return (windowSize.inMilliseconds * sampleRateHz) ~/ 1000;
  }

  /// Adds `samples` to the buffer, overwriting the oldest samples when full.
  void push(Iterable<int> samples) {
    for (final s in samples) {
      _data[_writeIdx] = s;
      _writeIdx = (_writeIdx + 1) % capacity;
      if (_filled < capacity) _filled++;
    }
  }

  /// Returns the current contents in chronological order — oldest first,
  /// most recent last. Length is `filledSamples`, never more than `capacity`.
  List<int> snapshot() {
    if (_filled == 0) return const [];
    if (_filled < capacity) {
      return List<int>.of(_data.take(_writeIdx));
    }
    return [..._data.sublist(_writeIdx), ..._data.sublist(0, _writeIdx)];
  }

  /// Zeroes every cell of the buffer and resets the write cursor. Used when
  /// recording stops (spec: "Buffer cleared on stop").
  void clear() {
    for (var i = 0; i < _data.length; i++) {
      _data[i] = 0;
    }
    _writeIdx = 0;
    _filled = 0;
  }

  int get filledSamples => _filled;

  Duration get filledDuration =>
      Duration(milliseconds: (_filled * 1000) ~/ sampleRateHz);

  /// Reads the PCM span `[newest − offsetFromNewest − length, newest −
  /// offsetFromNewest]`, measured back from the most recently pushed
  /// sample. The requested range is clamped to whatever content the buffer
  /// actually holds (`snapshot()`'s length) and the clamp is always
  /// reported via [SpanRead.clamped] — callers (NUI bundling)
  /// must not silently persist less than they asked for.
  ///
  /// A request that falls entirely outside available content — offset
  /// beyond `filledDuration`, or a length that would only reach cells that
  /// have already been overwritten — returns an empty-samples [SpanRead]
  /// with zero coverage and `clamped: true`. Both durations must be
  /// non-negative; a zero-length request is valid and returns an empty
  /// span at the requested offset (clamped only if that offset itself is
  /// beyond available content).
  SpanRead readSpan({
    required Duration offsetFromNewest,
    required Duration length,
  }) {
    if (offsetFromNewest.isNegative) {
      throw ArgumentError.value(
        offsetFromNewest,
        'offsetFromNewest',
        'must not be negative',
      );
    }
    if (length.isNegative) {
      throw ArgumentError.value(length, 'length', 'must not be negative');
    }

    final content = snapshot();
    final n = content.length;
    final offsetSamples = _samplesFor(offsetFromNewest);
    final lengthSamples = _samplesFor(length);

    // Requested range in content indices (oldest-first array): the newest
    // sample sits at index n, exclusive, so "offsetFromNewest" back from
    // there lands at `end`, and `length` further back lands at `start`.
    final requestedEnd = n - offsetSamples;
    final requestedStart = requestedEnd - lengthSamples;
    final end = requestedEnd.clamp(0, n);
    final start = requestedStart.clamp(0, n);

    final samples =
        start < end ? content.sublist(start, end) : const <int>[];
    final clamped = start != requestedStart || end != requestedEnd;

    return SpanRead(
      samples: samples,
      sampleRateHz: sampleRateHz,
      requestedOffset: offsetFromNewest,
      requestedLength: length,
      coveredOffset: _durationFor(n - end),
      coveredLength: _durationFor(end - start),
      clamped: clamped,
    );
  }

  int _samplesFor(Duration d) => (d.inMilliseconds * sampleRateHz) ~/ 1000;

  Duration _durationFor(int samples) =>
      Duration(milliseconds: (samples * 1000) ~/ sampleRateHz);
}

/// Result of [RingBuffer.readSpan]: the PCM span actually returned, plus
/// the requested range and whether it had to be clamped to available
/// content. Consumers (NUI bundling for the auto trigger and the manual
/// flag) use [clamped]/[coveredLength] to show the actually-covered span
/// before persisting a bundle.
class SpanRead {
  /// Samples covering `[coveredOffset, coveredOffset + coveredLength]`
  /// back from the newest sample, in chronological order (oldest first).
  final List<int> samples;
  final int sampleRateHz;

  /// What the caller asked for.
  final Duration requestedOffset;
  final Duration requestedLength;

  /// What the buffer actually had available, after clamping.
  final Duration coveredOffset;
  final Duration coveredLength;

  /// True when the covered range differs from the requested range —
  /// either edge was clamped to the buffer's available content.
  final bool clamped;

  const SpanRead({
    required this.samples,
    required this.sampleRateHz,
    required this.requestedOffset,
    required this.requestedLength,
    required this.coveredOffset,
    required this.coveredLength,
    required this.clamped,
  });
}
