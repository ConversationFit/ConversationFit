import 'dart:async';
import 'package:conversationfit/features/comprehension/comprehension_dispatcher.dart';
import 'package:conversationfit/features/comprehension/rule_classifier.dart';
import 'package:conversationfit/features/stt/stt_engine.dart';
import 'package:flutter_test/flutter_test.dart';

SttResult _stt(String t) => SttResult(transcript: t, latencyMs: 0);

void main() {
  group('ComprehensionDispatcher — LLM path (source = "llm")', () {
    test('LLM responds in time → source=llm, trouble from LLM', () async {
      final dispatcher = ComprehensionDispatcher(
        llmClassify: (transcript) async =>
            (trouble: true, latencyMs: 42, evidence: 'Was hast du gesagt?'),
      );
      final r = await dispatcher.classify(
          _stt('Was hast du gesagt? Ich habe das nicht verstanden.'));
      expect(r.source, sourceLlm);
      expect(r.trouble, true);
      expect(r.latencyMs, 42);
    });

    test('LLM no-trouble response is preserved', () async {
      final dispatcher = ComprehensionDispatcher(
        llmClassify: (transcript) async =>
            (trouble: false, latencyMs: 10, evidence: null),
      );
      final r = await dispatcher.classify(_stt('Das Wetter ist schön.'));
      expect(r.source, sourceLlm);
      expect(r.trouble, false);
    });
  });

  group('ComprehensionDispatcher — rule fallback (source = "rule_fallback")',
      () {
    test('LLM exceeds timeout → rule classifier runs', () async {
      final dispatcher = ComprehensionDispatcher(
        llmClassify: (transcript) async {
          await Future.delayed(const Duration(seconds: 1));
          return (trouble: false, latencyMs: 1000, evidence: null);
        },
        llmTimeout: const Duration(milliseconds: 50),
      );
      final r = await dispatcher.classify(_stt('Hä? Was?'));
      expect(r.source, sourceRuleFallback);
      expect(r.trouble, true,
          reason: 'rule classifier hits on "hä" cue');
      expect(r.latencyMs, lessThan(50));
    });

    test('fallback returns trouble=false when no cue matches', () async {
      final dispatcher = ComprehensionDispatcher(
        llmClassify: (transcript) async {
          await Future.delayed(const Duration(seconds: 1));
          return (trouble: false, latencyMs: 1000, evidence: null);
        },
        llmTimeout: const Duration(milliseconds: 50),
      );
      final r = await dispatcher.classify(_stt('Schönes Wetter heute.'));
      expect(r.source, sourceRuleFallback);
      expect(r.trouble, false);
    });

    test('custom rule classifier injection respected', () async {
      final dispatcher = ComprehensionDispatcher(
        llmClassify: (transcript) async {
          await Future.delayed(const Duration(seconds: 1));
          return (trouble: false, latencyMs: 1000, evidence: null);
        },
        llmTimeout: const Duration(milliseconds: 30),
        rule: RuleClassifier(cues: const ['xyzzy']),
      );
      final r = await dispatcher.classify(_stt('Was hast du gesagt?'));
      expect(r.source, sourceRuleFallback);
      expect(r.trouble, false,
          reason: 'custom cues list overrides default cues');
    });
  });

  group('buildLlmClassifyCall + parser integration', () {
    test('"TROUBLE" raw response → trouble=true', () async {
      final call = buildLlmClassifyCall((prompt) async => 'TROUBLE');
      final out = await call('whatever');
      expect(out.trouble, true);
    });
    test('"CLEAR" raw response → trouble=false', () async {
      final call = buildLlmClassifyCall((prompt) async => 'CLEAR');
      final out = await call('whatever');
      expect(out.trouble, false);
    });
    test('unparseable raw response routes to rule fallback', () async {
      final dispatcher = ComprehensionDispatcher(
        llmClassify: buildLlmClassifyCall((prompt) async => 'Vielleicht'),
      );
      final r = await dispatcher.classify(_stt('Hä?'));
      expect(r.source, sourceRuleFallback,
          reason: 'unparseable LLM falls through to rule path');
      expect(r.trouble, true);
    });
  });

  group('ComprehensionDispatcher — evidence gate', () {
    // The mechanism: a TROUBLE verdict survives only if the phrase the model
    // quoted actually occurs in the transcript. On device the LLM returns
    // trouble on a large share of live-speech windows; this is what stops an
    // unsupported one from becoming an NUI.
    const transcript = 'Hallo, ich war gestern im Kino. Was hast du gesagt?';
    const cueFree = 'Hallo, ich war gestern im Kino. Das war ein schöner Film.';

    test('quoted phrase present in the transcript → trouble stands', () async {
      final d = ComprehensionDispatcher(
        llmClassify: (t) async =>
            (trouble: true, latencyMs: 5, evidence: 'Was hast du gesagt?'),
      );
      final r = await d.classify(_stt(transcript));
      expect(r.trouble, true);
      expect(r.source, sourceLlm);
      expect(r.evidence, 'Was hast du gesagt?');
    });

    test('hallucinated quote → DOWNGRADED to not-trouble', () async {
      final d = ComprehensionDispatcher(
        llmClassify: (t) async => (
          trouble: true,
          latencyMs: 5,
          evidence: 'Kannst du das bitte wiederholen?'
        ),
      );
      final r = await d.classify(_stt(cueFree));
      expect(r.trouble, false, reason: 'quote does not occur in the transcript');
      expect(r.source, sourceLlm, reason: 'the LLM did decide — it decided wrong');
      expect(r.evidence, isNull);
    });

    test('TROUBLE with no quote at all → downgraded', () async {
      final d = ComprehensionDispatcher(
        llmClassify: (t) async => (trouble: true, latencyMs: 5, evidence: null),
      );
      final r = await d.classify(_stt(cueFree));
      expect(r.trouble, false);
      expect(r.evidence, isNull);
    });

    test('formatting-only differences still verify', () async {
      final d = ComprehensionDispatcher(
        llmClassify: (t) async =>
            (trouble: true, latencyMs: 5, evidence: 'was hast du gesagt'),
      );
      expect((await d.classify(_stt(transcript))).trouble, true);
    });

    test('CLEAR is untouched by the gate', () async {
      final d = ComprehensionDispatcher(
        llmClassify: (t) async => (trouble: false, latencyMs: 5, evidence: null),
      );
      final r = await d.classify(_stt(cueFree));
      expect(r.trouble, false);
      expect(r.source, sourceLlm);
    });

    test('LLM no + rule hit: detected through rule_complement', () async {
      final d = ComprehensionDispatcher(
        llmClassify: (t) async => (trouble: false, latencyMs: 5, evidence: null),
      );
      final r = await d.classify(_stt(transcript));
      expect(r.trouble, true);
      expect(r.source, sourceRuleComplement);
      expect(r.evidence, isNotNull);
      expect(r.llmVerdict, 'no');
      expect(r.ruleVerdict, 'hit');
    });

    test('LLM trouble with a rejected quote + rule hit: rule_complement',
        () async {
      final d = ComprehensionDispatcher(
        llmClassify: (t) async =>
            (trouble: true, latencyMs: 5, evidence: 'erfundenes Zitat'),
      );
      final r = await d.classify(_stt(transcript));
      expect(r.source, sourceRuleComplement);
      expect(r.trouble, true);
      expect(r.llmVerdict, 'rejected');
    });

    test('LLM no + rule miss: not detected', () async {
      final d = ComprehensionDispatcher(
        llmClassify: (t) async => (trouble: false, latencyMs: 5, evidence: null),
      );
      final r = await d.classify(_stt(cueFree));
      expect(r.trouble, false);
      expect(r.source, sourceLlm);
      expect(r.llmVerdict, 'no');
      expect(r.ruleVerdict, 'miss');
    });

    test('an unreliable transcript is never detected, even with a rule hit',
        () async {
      var called = false;
      final d = ComprehensionDispatcher(
        llmClassify: (t) async {
          called = true;
          return (trouble: false, latencyMs: 5, evidence: null);
        },
      );
      final looped = List.filled(6, 'Wie bitte?').join(' ');
      final r = await d.classify(_stt(looped));
      expect(r.trouble, false);
      expect(r.source, sourceUnreliableTranscript);
      expect(called, false);
    });

    test('rule fallback reports the cue that matched as its evidence', () async {
      final d = ComprehensionDispatcher(
        llmClassify: (t) async => throw TimeoutException('slow'),
      );
      final r = await d.classify(_stt('Hä? Ich habe nichts verstanden.'));
      expect(r.source, sourceRuleFallback);
      expect(r.trouble, true);
      expect(r.evidence, isNotNull,
          reason: 'a fallback verdict must say which cue produced it');
    });
  });

  // LLM-decided NUIs could quote a
  // phrase that carried no trouble cue at all, and those that survived a cue
  // check were repetition loops.
  group('ComprehensionDispatcher — trouble-bearing evidence', () {
    test('quote that exists but carries no cue is downgraded', () async {
      final dispatcher = ComprehensionDispatcher(
        llmClassify: (t) async => (
          trouble: true,
          latencyMs: 5,
          evidence: 'Ich war gestern im Kino',
        ),
      );
      final r = await dispatcher
          .classify(_stt('Ich war gestern im Kino. Danach sind wir heim.'));
      expect(r.source, sourceLlm);
      expect(r.trouble, false,
          reason: 'the quote is real but signals no comprehension trouble');
      expect(r.evidence, isNull);
    });

    test('the evidence gate consults the dispatcher\'s own cue lexicon',
        () async {
      // One curated lexicon: a dispatcher configured with its own
      // cues must have the evidence gate read THAT list, not the defaults.
      final custom = RuleClassifier(cues: const ['noch einmal bitte']);
      final dispatcher = ComprehensionDispatcher(
        llmClassify: (t) async => (
          trouble: true,
          latencyMs: 5,
          evidence: 'noch einmal bitte',
        ),
        rule: custom,
      );
      final r = await dispatcher
          .classify(_stt('Sag das noch einmal bitte. Wir gehen gleich.'));
      expect(r.source, sourceLlm);
      expect(r.trouble, true, reason: 'the custom cue is in the transcript');
      expect(r.evidence, 'noch einmal bitte');
    });

    test('a default cue is not evidence once the lexicon is overridden',
        () async {
      final dispatcher = ComprehensionDispatcher(
        llmClassify: (t) async =>
            (trouble: true, latencyMs: 5, evidence: 'Hä?'),
        rule: RuleClassifier(cues: const ['noch einmal bitte']),
      );
      final r = await dispatcher.classify(_stt('Hä? Wir gehen gleich.'));
      expect(r.trouble, false);
      expect(r.evidence, isNull);
    });

    test('a quote resolving only inside a word is not evidence', () async {
      // The interrogative hole: "Was?" occurs nowhere in this transcript as a
      // question, only as the tail of "Etwas".
      final dispatcher = ComprehensionDispatcher(
        llmClassify: (t) async =>
            (trouble: true, latencyMs: 5, evidence: 'Was?'),
      );
      final r = await dispatcher
          .classify(_stt('Etwas Neues war dabei. Wir gehen morgen.'));
      expect(r.source, sourceLlm);
      expect(r.trouble, false);
      expect(r.evidence, isNull);
    });

    test('a quote missing the transcript\'s question mark still stands',
        () async {
      final dispatcher = ComprehensionDispatcher(
        llmClassify: (t) async => (trouble: true, latencyMs: 5, evidence: 'was'),
      );
      final r =
          await dispatcher.classify(_stt('Er hat etwas gemurmelt. Was?'));
      expect(r.trouble, true,
          reason: 'the transcript asked it, whatever the model re-typed');
      expect(r.evidence, 'was');
    });

    test('quote carrying a cue still stands', () async {
      final dispatcher = ComprehensionDispatcher(
        llmClassify: (t) async => (
          trouble: true,
          latencyMs: 5,
          evidence: 'Das habe ich nicht verstanden',
        ),
      );
      final r = await dispatcher
          .classify(_stt('Wie geht es dir? Das habe ich nicht verstanden.'));
      expect(r.trouble, true);
      expect(r.evidence, 'Das habe ich nicht verstanden');
    });
  });

  group('ComprehensionDispatcher — unreliable transcript gate', () {
    test('repetition loop never reaches the LLM', () async {
      var llmCalls = 0;
      final dispatcher = ComprehensionDispatcher(
        llmClassify: (t) async {
          llmCalls++;
          return (trouble: true, latencyMs: 5, evidence: 'Was ist das?');
        },
      );
      final r = await dispatcher.classify(_stt('Was ist das? Was ist das?'));
      expect(llmCalls, 0, reason: 'a window we cannot trust is not judged');
      expect(r.source, sourceUnreliableTranscript);
      expect(r.trouble, false);
      expect(r.evidence, isNull);
    });

    test('repetition loop is not rescued by the rule fallback either',
        () async {
      final dispatcher = ComprehensionDispatcher(
        llmClassify: (t) async {
          await Future.delayed(const Duration(seconds: 1));
          return (trouble: false, latencyMs: 1000, evidence: null);
        },
        llmTimeout: const Duration(milliseconds: 50),
      );
      // Three repeats, not a doublet (the reliability
      // gate exempts only a run of exactly two), still a loop, and "wie bitte"
      // would otherwise be a rule cue.
      final r =
          await dispatcher.classify(_stt('Wie bitte? Wie bitte? Wie bitte?'));
      expect(r.source, sourceUnreliableTranscript);
      expect(r.trouble, false);
    });

    test('an annotation-only window is not judged as speech', () async {
      var llmCalls = 0;
      final dispatcher = ComprehensionDispatcher(
        llmClassify: (t) async {
          llmCalls++;
          return (trouble: true, latencyMs: 5, evidence: '[Muah]');
        },
      );
      final r = await dispatcher.classify(_stt('[Muah] [Muah] [Muah]'));
      expect(llmCalls, 0);
      expect(r.trouble, false);
    });

    test('ordinary speech is unaffected', () async {
      var llmCalls = 0;
      final dispatcher = ComprehensionDispatcher(
        llmClassify: (t) async {
          llmCalls++;
          return (trouble: false, latencyMs: 5, evidence: null);
        },
      );
      final r = await dispatcher
          .classify(_stt('Wir waren in der Stadt. Danach sind wir heim.'));
      expect(llmCalls, 1);
      expect(r.source, sourceLlm);
    });
  });

  // A transcript whose
  // word count is implausible for the speech actually detected this cycle is
  // a decode failure, judged after the repetition/annotation checks and
  // before either classifier runs.
  group('ComprehensionDispatcher: implausible word rate gate', () {
    // 25 distinct words, well above maxWordsPerSpeechSecond (20) for 1 s of
    // detected speech. Distinct tokens so neither repetition rule fires
    // first: this transcript must reach the word-rate check on its own.
    String fastTranscript() =>
        List.generate(25, (i) => 'wort$i').join(' ');

    test('exceeding the ceiling for the given detectedSpeech classifies as '
        'unreliable transcript without calling the LLM or rule classifier',
        () async {
      var llmCalls = 0;
      final dispatcher = ComprehensionDispatcher(
        llmClassify: (t) async {
          llmCalls++;
          return (trouble: true, latencyMs: 5, evidence: t);
        },
      );
      final r = await dispatcher.classify(
        _stt(fastTranscript()),
        detectedSpeech: const Duration(seconds: 1),
      );
      expect(llmCalls, 0, reason: 'an implausible word rate is not judged');
      expect(r.source, sourceUnreliableTranscript);
      expect(r.trouble, false);
      expect(r.evidence, isNull);
      expect(r.reason, 'implausible_word_rate');
    });

    test('the same text with detectedSpeech null goes through to the '
        'classifier', () async {
      var llmCalls = 0;
      final dispatcher = ComprehensionDispatcher(
        llmClassify: (t) async {
          llmCalls++;
          return (trouble: false, latencyMs: 5, evidence: null);
        },
      );
      final r = await dispatcher.classify(_stt(fastTranscript()));
      expect(llmCalls, 1,
          reason: 'no measurement means the check fails open');
      expect(r.source, sourceLlm);
    });

    test('a normal rate goes through', () async {
      var llmCalls = 0;
      final dispatcher = ComprehensionDispatcher(
        llmClassify: (t) async {
          llmCalls++;
          return (trouble: false, latencyMs: 5, evidence: null);
        },
      );
      final r = await dispatcher.classify(
        _stt('Wir waren gestern in der Stadt und haben Brot gekauft'),
        detectedSpeech: const Duration(seconds: 5),
      );
      expect(llmCalls, 1);
      expect(r.source, sourceLlm);
    });
  });
}
