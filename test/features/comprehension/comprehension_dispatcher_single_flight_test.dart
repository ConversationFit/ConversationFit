import 'dart:async';
import 'package:conversationfit/features/comprehension/comprehension_dispatcher.dart';
import 'package:conversationfit/features/stt/stt_engine.dart';
import 'package:flutter_test/flutter_test.dart';

/// The timeout bounds how long the dispatcher WAITS, not how long the device
/// computes: flutter_gemma's synchronous `getResponse()` has no cancel token,
/// so a timed-out inference is still running when the next cycle arrives.
/// These tests pin what the dispatcher does with that overlap. The fakes never
/// resolve on their own, which is the point: a real slow device is exactly a
/// call that has not come back yet.
SttResult _stt(String t) => SttResult(transcript: t, latencyMs: 0);

/// Let pending microtasks land, so a detached completion is observable.
Future<void> _settle() => Future<void>.delayed(Duration.zero);

typedef _LlmResult = ({bool trouble, int latencyMs, String? evidence});

/// The dispatcher's injected clock. Every slot stamp and every hang-escape
/// check reads it, so a test moves time instead of spending it: the slot's
/// deadline is a QUARTER HOUR of wall clock, and even the cycle gaps it has to
/// be checked against are 30 s and up.
class _FakeClock {
  DateTime _t = DateTime.utc(2100, 1, 19, 0, 0, 0);

  DateTime call() => _t;

  void advance(Duration d) => _t = _t.add(d);
}

/// An LLM that answers only when the test says so, and that records every
/// call it received. The call COUNT is the assertion that matters here.
class _ManualLlm {
  final pending = <Completer<_LlmResult>>[];

  int get calls => pending.length;

  Future<_LlmResult> call(String transcript) {
    final completer = Completer<_LlmResult>();
    pending.add(completer);
    return completer.future;
  }

  /// Answer every parked inference, so no `Future.timeout` timer is left
  /// running past the end of a test. Nothing is asserted on the results: by
  /// this point their cycles have long since been reported.
  void answerAll() {
    for (final c in pending) {
      if (!c.isCompleted) {
        c.complete((trouble: false, latencyMs: 1, evidence: null));
      }
    }
  }
}

/// Same, one layer lower: raw model text, so the verdict goes through the real
/// [buildLlmClassifyCall] parser and can raise the library-private unparseable
/// marker that tests cannot construct themselves.
class _ManualRawLlm {
  final pending = <Completer<String>>[];

  int get calls => pending.length;

  Future<String> call(String prompt) {
    final completer = Completer<String>();
    pending.add(completer);
    return completer.future;
  }
}

void main() {
  group('ComprehensionDispatcher: single-flight LLM', () {
    test('a cycle overlapping a still-running inference never calls the LLM',
        () async {
      final clock = _FakeClock();
      final llm = _ManualLlm();
      final d = ComprehensionDispatcher(
        llmClassify: llm.call,
        // The shipped value, because nothing here needs the timeout to fire:
        // the second cycle is answered by the slot check, not by waiting.
        llmTimeout: const Duration(seconds: 5),
        now: clock.call,
      );

      // Cycle 1 parks on the device and is deliberately NOT awaited: this is
      // the state the gate exists for, an inference that has not come back.
      final first = d.classify(_stt('Hä? Was?'));
      expect(llm.calls, 1);

      // Cycle 2, one minimum cycle interval later.
      clock.advance(const Duration(seconds: 30));
      final second = await d.classify(_stt('Hä? Was?'));
      expect(llm.calls, 1,
          reason: 'a second inference must not be started on top of the first');
      expect(second.source, sourceRuleFallback);
      expect(second.reason, reasonLlmBusy,
          reason: 'a busy skip must not read as a timeout');
      expect(second.trouble, true, reason: 'rule classifier hits on "hä" cue');

      // The device finishes; the slot is free and the next cycle uses it.
      llm.pending[0].complete((trouble: false, latencyMs: 900, evidence: null));
      expect((await first).source, sourceRuleComplement);
      await _settle();

      final thirdFuture = d.classify(_stt('Schönes Wetter heute.'));
      expect(llm.calls, 2, reason: 'the slot was released on completion');
      llm.pending[1].complete((trouble: false, latencyMs: 7, evidence: null));
      final third = await thirdFuture;
      expect(third.source, sourceLlm);
      expect(third.latencyMs, 7);
      expect(third.reason, isNull, reason: 'an LLM verdict explains nothing');
    });

    test('the slot is released by a normal in-time answer too', () async {
      final llm = _ManualLlm();
      final d = ComprehensionDispatcher(
        llmClassify: llm.call,
        llmTimeout: const Duration(seconds: 5),
      );

      final firstFuture = d.classify(_stt('Schönes Wetter heute.'));
      llm.pending[0].complete((trouble: false, latencyMs: 12, evidence: null));
      expect((await firstFuture).source, sourceLlm);

      final secondFuture = d.classify(_stt('Schönes Wetter heute.'));
      expect(llm.calls, 2, reason: 'nothing was left in flight');
      llm.pending[1].complete((trouble: false, latencyMs: 13, evidence: null));
      expect((await secondFuture).source, sourceLlm);
    });

    // A short configured timeout must not expire the inference slot before
    // the next cycle. This test uses 5 s; the production default is 20 s.
    test(
        'a 5 s timeout with cycles 30 s apart still gates '
        'every cycle until the hang escape', () async {
      final clock = _FakeClock();
      final llm = _ManualLlm();
      final d = ComprehensionDispatcher(
        llmClassify: llm.call,
        llmTimeout: const Duration(seconds: 5),
        now: clock.call,
      );

      // Cycle 1 takes the slot and never comes back. Not awaited: on the real
      // clock it is still inside its 5 s wait, which is exactly the device
      // state a following cycle has to cope with.
      final first = d.classify(_stt('Hä? Was?'));
      expect(llm.calls, 1);

      // Cycles 2 and 3, one and two cycle intervals later.
      clock.advance(const Duration(seconds: 30));
      final second = await d.classify(_stt('Hä? Was?'));
      expect(llm.calls, 1, reason: '30 s in, the inference is still running');
      expect(second.reason, reasonLlmBusy);

      clock.advance(const Duration(seconds: 30));
      final third = await d.classify(_stt('Hä? Was?'));
      expect(llm.calls, 1, reason: '60 s in, it is STILL the same inference');
      expect(third.reason, reasonLlmBusy);

      // Past the hang escape the slot is treated as free, so a genuinely lost
      // platform reply cannot cost the rest of the session.
      clock.advance(ComprehensionDispatcher.slotHangEscape);
      final fourth = d.classify(_stt('Hä? Was?'));
      expect(llm.calls, 2,
          reason: 'the hang escape must still admit a new inference');

      llm.answerAll();
      await first;
      await fourth;
    });

    // The same guarantee at the OTHER end of the settings range, which is
    // where the deadline was too tight to keep it: at 10 minutes the hang
    // escape EQUALLED the maximum configurable cycle interval (600 s, the
    // `settings_service.dart` cap) and [_llmSlotTaken] compares with a strict
    // `<`, so an operator running at the cap had a lost inference read expired
    // on the very next tick, with the gate open again. The margin also has to
    // absorb the STT+classify lag that makes a real tick land later than its
    // nominal interval.
    test('at the MAXIMUM configurable cycle interval the next tick still sees '
        'a busy slot', () async {
      final clock = _FakeClock();
      final llm = _ManualLlm();
      final d = ComprehensionDispatcher(
        llmClassify: llm.call,
        llmTimeout: const Duration(seconds: 5),
        now: clock.call,
      );

      final first = d.classify(_stt('Hä? Was?'));
      expect(llm.calls, 1);

      clock.advance(const Duration(seconds: 600));
      expect((await d.classify(_stt('Hä? Was?'))).reason, reasonLlmBusy,
          reason: 'the hang escape must outlast the largest interval settings '
              'allow, not merely equal it');
      expect(llm.calls, 1);

      // One tick's worth of STT+classify lag on top, still inside the margin.
      clock.advance(const Duration(seconds: 30));
      expect((await d.classify(_stt('Hä? Was?'))).reason, reasonLlmBusy);
      expect(llm.calls, 1);

      llm.answerAll();
      await first;
    });
  });

  group('ComprehensionDispatcher: detached inference completion', () {
    test('a late unparseable verdict is swallowed, never an unhandled error',
        () async {
      final raw = _ManualRawLlm();
      final escaped = <Object>[];

      await runZonedGuarded(() async {
        final d = ComprehensionDispatcher(
          llmClassify: buildLlmClassifyCall(raw.call),
          llmTimeout: const Duration(milliseconds: 1),
        );

        final first = await d.classify(_stt('Hä? Was?'));
        expect(first.source, sourceRuleFallback);
        expect(raw.calls, 1);

        // The device answers long after the dispatcher stopped waiting, and
        // the model emitted no verdict token: buildLlmClassifyCall raises the
        // unparseable marker onto a future nobody is awaiting any more.
        raw.pending[0].complete('Vielleicht');
        await _settle();

        // Still usable, and the failed inference gave the slot back.
        final secondFuture = d.classify(_stt('Schönes Wetter heute.'));
        expect(raw.calls, 2,
            reason: 'the late failure released the single-flight slot');
        raw.pending[1].complete('CLEAR');
        final second = await secondFuture;
        expect(second.source, sourceLlm);
        expect(second.trouble, false);
      }, (error, stack) {
        escaped.add(error);
      });

      expect(escaped, isEmpty,
          reason: 'the detached completion must not reach the zone handler');
    });

    test('a late thrown plugin error is swallowed the same way', () async {
      final llm = _ManualLlm();
      final escaped = <Object>[];

      await runZonedGuarded(() async {
        final d = ComprehensionDispatcher(
          llmClassify: llm.call,
          llmTimeout: const Duration(milliseconds: 1),
        );

        expect((await d.classify(_stt('Hä? Was?'))).source, sourceRuleFallback);

        llm.pending[0].completeError(StateError('session closed under us'));
        await _settle();

        final nextFuture = d.classify(_stt('Schönes Wetter heute.'));
        expect(llm.calls, 2);
        llm.pending[1].complete((trouble: false, latencyMs: 9, evidence: null));
        expect((await nextFuture).source, sourceLlm);
      }, (error, stack) {
        escaped.add(error);
      });

      expect(escaped, isEmpty);
    });
  });

  group('ComprehensionDispatcher: the slot cannot get stuck', () {
    // The gate's failure mode if nothing else existed: the ONLY thing that
    // gives the slot back is the inference reporting in, and an inference can
    // fail to ever report in. flutter_gemma 0.15.0 can orphan the platform
    // reply of a synchronous `getResponse()` when the engine is closed under
    // it, and an orphaned reply is a future that never settles. One of those
    // would otherwise turn the LLM off for the rest of the session.
    //
    // Driven on the injected clock, never on wall time: the hang escape is a
    // deliberately long deadline (15 minutes, strictly past the 600 s maximum
    // cycle interval), and a test that sleeps through a scaled-down version of
    // it is testing a ratio production never runs.
    test('a slot whose inference never reports back expires', () async {
      final clock = _FakeClock();
      final llm = _ManualLlm();
      final d = ComprehensionDispatcher(
        llmClassify: llm.call,
        llmTimeout: const Duration(seconds: 5),
        now: clock.call,
      );

      final first = d.classify(_stt('Hä? Was?'));
      clock.advance(const Duration(seconds: 30));
      expect((await d.classify(_stt('Hä? Was?'))).reason, reasonLlmBusy,
          reason: 'still inside the hang escape');

      // Past the deadline with the fake still silent, i.e. hung.
      clock.advance(ComprehensionDispatcher.slotHangEscape);

      final revived = d.classify(_stt('Schönes Wetter heute.'));
      expect(llm.calls, 2, reason: 'the expired slot let the LLM run again');
      llm.pending[1].complete((trouble: false, latencyMs: 11, evidence: null));
      expect((await revived).source, sourceLlm);

      llm.answerAll();
      await first;
    });

    test('an expired inference cannot free its successor\'s slot', () async {
      // The bounded part of the stacking tradeoff: one expiry lets a second
      // inference start, and that is all it may cost. When the first one
      // finally lands it must not hand away a slot it no longer owns, or the
      // gate would be open for a third.
      final clock = _FakeClock();
      final llm = _ManualLlm();
      final d = ComprehensionDispatcher(
        llmClassify: llm.call,
        llmTimeout: const Duration(seconds: 5),
        now: clock.call,
      );

      final first = d.classify(_stt('Hä? Was?'));
      clock.advance(ComprehensionDispatcher.slotHangEscape);
      final second = d.classify(_stt('Hä? Was?'));
      expect(llm.calls, 2);

      // The long-lost first inference finally answers.
      llm.pending[0].complete((trouble: false, latencyMs: 9000, evidence: null));
      await first;
      await _settle();

      clock.advance(const Duration(seconds: 30));
      final third = await d.classify(_stt('Hä? Was?'));
      expect(llm.calls, 2, reason: 'the second inference still holds the slot');
      expect(third.reason, reasonLlmBusy);

      llm.answerAll();
      await second;
    });

    test('reset() frees the slot at once, for engine start/stop', () async {
      final clock = _FakeClock();
      final llm = _ManualLlm();
      final d = ComprehensionDispatcher(
        llmClassify: llm.call,
        llmTimeout: const Duration(seconds: 5),
        now: clock.call,
      );

      final first = d.classify(_stt('Hä? Was?'));
      clock.advance(const Duration(seconds: 30));
      expect((await d.classify(_stt('Hä? Was?'))).reason, reasonLlmBusy);

      // What `DetectionEngine.start`/`stop` call: whatever the last session
      // left running is not this session's problem.
      d.reset();

      final second = d.classify(_stt('Hä? Was?'));
      expect(llm.calls, 2,
          reason: 'the LLM was asked again, so the slot really was freed');

      // The inference that was reset out of the way finally lands. It owns
      // nothing now, and must not free the slot its successor is holding.
      llm.pending[0].complete((trouble: false, latencyMs: 9000, evidence: null));
      await first;
      await _settle();
      clock.advance(const Duration(seconds: 30));
      expect((await d.classify(_stt('Hä? Was?'))).reason, reasonLlmBusy);
      expect(llm.calls, 2);

      llm.answerAll();
      await second;
    });
  });

  group('ComprehensionDispatcher: fallback reasons are distinguishable', () {
    test('an inference that outstays the timeout reads as llm_timeout',
        () async {
      final llm = _ManualLlm();
      final d = ComprehensionDispatcher(
        llmClassify: llm.call,
        // A real timer, deliberately the smallest one that still fires: the
        // fake never answers, so there is no race to lose.
        llmTimeout: const Duration(milliseconds: 1),
      );

      final result = await d.classify(_stt('Hä? Was?'));
      expect(llm.calls, 1, reason: 'the LLM WAS asked, it just did not answer');
      expect(result.source, sourceRuleFallback);
      expect(result.reason, reasonLlmTimeout);

      llm.answerAll();
    });

    test('an in-time but unrecognisable verdict reads as llm_unparseable',
        () async {
      final raw = _ManualRawLlm();
      final d = ComprehensionDispatcher(
        llmClassify: buildLlmClassifyCall(raw.call),
        llmTimeout: const Duration(seconds: 5),
      );

      final pending = d.classify(_stt('Hä? Was?'));
      raw.pending[0].complete('Vielleicht');
      final result = await pending;

      expect(result.source, sourceRuleFallback);
      expect(result.reason, reasonLlmUnparseable,
          reason: 'the model answered in time, it just answered nothing usable');
      expect(result.evidence, isNotNull, reason: 'the rule cue still reports');
    });

    test('an LLM verdict carries no reason at all', () async {
      final llm = _ManualLlm();
      final d = ComprehensionDispatcher(
        llmClassify: llm.call,
        llmTimeout: const Duration(seconds: 5),
      );

      final pending = d.classify(_stt('Schönes Wetter heute.'));
      llm.pending[0].complete((trouble: false, latencyMs: 8, evidence: null));
      expect((await pending).reason, isNull);
    });
  });

  group('ComprehensionDispatcher: no LLM in this build', () {
    // `FeatureFlags.slmClassification` off, expressed as the stage's own
    // absent seam: `llmClassify: null`. There is no
    // callback, so "the LLM was never asked" needs no assertion on a call
    // count and no bool to stay in sync with.
    //
    // Every cycle of such a session used to record `llm_unparseable`,
    // borrowed from the "model emitted no recognisable verdict" seam the OFF
    // wiring reached the fallback through with a placeholder callback that
    // returned the empty string. That is a claim about a model that was never
    // built, and it reads exactly like a genuinely broken one.
    test('classify goes straight to the rule fallback with llm_disabled',
        () async {
      final d = ComprehensionDispatcher(
        llmClassify: null,
        llmTimeout: const Duration(seconds: 5),
      );

      final result = await d.classify(_stt('Hä? Was?'));

      expect(result.source, sourceRuleFallback);
      expect(result.reason, reasonLlmDisabled);
      expect(result.reason, isNot(reasonLlmUnparseable),
          reason: 'nothing was asked, so nothing answered unparseably');
      expect(result.trouble, isTrue, reason: 'the rule cue still decides');
      expect(result.evidence, 'hä');
    });

    test('the slot is never taken, so cycles never gate each other', () async {
      final clock = _FakeClock();
      final d = ComprehensionDispatcher(
        llmClassify: null,
        now: clock.call,
      );

      for (var i = 0; i < 3; i++) {
        final result = await d.classify(_stt('Hä? Was?'));
        expect(result.reason, reasonLlmDisabled,
            reason: 'never llm_busy: no inference can be holding the slot');
        clock.advance(const Duration(seconds: 30));
      }
    });
  });
}
