import 'dart:async';

/// Process-wide serial chain for on-device STT work.
///
/// Whisper inference, the WAV-file review path, and the ephemeral-inbox
/// sweep must never overlap: two concurrent native whisper runs contend for
/// the same model/runtime, and an inbox sweep firing mid-transcription could
/// unlink a staged WAV out from under an in-flight call. This class threads
/// every such operation through one FIFO chain so they execute strictly in
/// call order, one at a time.
///
/// It is the STT-module analogue of `NuiWriter._serialized` /
/// `_serialTails` (see `lib/features/incidents/nui_writer.dart`) and
/// carries the same reasoning:
///
/// * The chain's tail is swapped in *synchronously*, before [work] runs, so
///   ordering is fixed by call order rather than scheduling luck.
/// * The tail advances through a [Completer] that always completes (via
///   [Future.whenComplete], on success or failure alike), so one failed
///   operation still lets whatever was queued behind it proceed. [work]'s
///   own result/error is untouched and propagates to this call's caller.
///
/// Unlike the writer, which keys a `static` map by its support-dir resolver,
/// this chain is a plain object each consumer holds a reference to. The
/// production process-wide chain is [shared]; every consumer's constructor
/// takes an injectable chain that *defaults* to [shared], and every test
/// injects a fresh `SttSerialChain()` instead. That injection is not
/// cosmetic: a genuinely global mid-flight chain left dangling when a
/// `flutter_test` case ends (e.g. a widget test that never pumps its
/// continuation) would wedge every later test's STT calls in the same
/// isolate waiting on a tail that can never advance under that test's
/// `FakeAsync` zone — exactly the hazard the writer doc documents. A fresh
/// instance per test keeps each test's chain independent.
///
/// ## Reentrancy
///
/// [run] detects reentry — a [run] call made from code already executing
/// inside *this* chain's current work item — and executes that inner work
/// **inline** instead of queueing it. Without this, a chained operation that
/// itself calls back into the chain would deadlock: the inner call would
/// wait on a tail the outer call is still holding. The concrete case is
/// [WhisperSttEngine.transcribe], which runs inside the chain and, in its
/// `finally`, calls `SttInbox.clearAll` — which also chains. Reentry makes
/// that cleanup run inline; a genuine external sweep (not nested in a
/// transcription) still queues.
///
/// Detection uses a per-instance zone marker: [work] runs in a child zone
/// carrying `#chainKey: this`, and [run] compares `Zone.current[#chainKey]`
/// against `this` at entry. A nested [run] on a *different* chain instance
/// sees a marker that is not itself and therefore still queues normally.
class SttSerialChain {
  /// The production process-wide chain. Consumers default their injectable
  /// chain to this so, left unconfigured, every STT call site in the running
  /// app shares one FIFO. Tests must inject a fresh [SttSerialChain] instead
  /// (see class doc, FakeAsync hazard).
  static final SttSerialChain shared = SttSerialChain();

  /// Zone key under which the currently-executing work item marks itself, so
  /// reentrant [run] calls can recognise they are already inside this chain.
  static const Object _chainKey = #sttSerialChainKey;

  Future<void> _tail = Future.value();

  /// Runs [work] as the next item on this chain, resolving to its result.
  ///
  /// If called from within this chain's current work item (reentry), [work]
  /// executes inline and the chain is not extended — see the class doc's
  /// Reentrancy section. Otherwise [work] is appended to the FIFO tail and
  /// runs only after everything submitted before it has finished; nothing
  /// submitted after it begins until it completes.
  Future<T> run<T>(Future<T> Function() work) {
    if (identical(Zone.current[_chainKey], this)) {
      // Reentrant: already holding the chain — run inline to avoid waiting
      // on a tail this very call stack is responsible for advancing.
      return work();
    }
    final previous = _tail;
    final completer = Completer<void>();
    _tail = completer.future;
    return previous
        .then(
          (_) => Zone.current
              .fork(zoneValues: {_chainKey: this}).run<Future<T>>(work),
        )
        .whenComplete(completer.complete);
  }
}
