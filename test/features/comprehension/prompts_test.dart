import 'package:conversationfit/features/comprehension/llm_model_config.dart';
import 'package:conversationfit/features/comprehension/llm_response_parser.dart';
import 'package:conversationfit/features/comprehension/prompts.dart';
import 'package:flutter_gemma/core/model.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('classifierPrompt verdict protocol', () {
    test('asks for the language-neutral verdict tokens', () {
      final prompt = classifierPrompt('irgendein Satz');
      expect(prompt.contains(verdictTroubleToken), true);
      expect(prompt.contains(verdictClearToken), true);
    });

    test('contains no natural-language yes/no verdict token', () {
      // The defect this protocol replaces: an English instruction that
      // demanded German verdict tokens. No language's yes/no belongs in
      // the prompt — the parser tolerates them inbound, we never ask.
      final prompt = classifierPrompt('irgendein Satz');
      expect(RegExp(r'\b(JA|NEIN|YES|NO)\b').hasMatch(prompt), false);
    });

    test('few-shot example sentences stay multilingual', () {
      // The examples are classifier input. The operator speaks
      // German and detection must stay German-capable — only the example
      // labels moved to the neutral tokens, not the sentences.
      final prompt = classifierPrompt('irgendein Satz');
      expect(prompt.contains('Hä? Was hast du gesagt?'), true);
      expect(prompt.contains('Sorry, what did you say?'), true);
    });
  });


  group('classifierPrompt quoted-evidence requirement', () {
    test('instructs the model to quote the supporting phrase', () {
      final prompt = classifierPrompt('irgendein Satz');
      expect(prompt.toLowerCase(), contains('quote'));
      expect(prompt.toLowerCase(), contains('transcript'));
    });

    test('every TROUBLE example demonstrates the quoted form', () {
      // The few-shot examples are the response grammar the model copies.
      // A bare `-> TROUBLE` example would teach it to skip the quote.
      final prompt = classifierPrompt('irgendein Satz');
      final troubleLines = prompt
          .split('\n')
          .where((l) => l.contains(verdictTroubleToken))
          .where((l) => l.trimLeft().startsWith('"'))
          .toList();
      expect(troubleLines, isNotEmpty, reason: 'expected few-shot examples');
      for (final line in troubleLines) {
        expect(line, contains('$verdictTroubleToken:'),
            reason: 'TROUBLE example must show the quoted form: $line');
      }
    });

    test('CLEAR needs no evidence and carries none in the examples', () {
      final prompt = classifierPrompt('irgendein Satz');
      for (final line in prompt.split('\n').where(
          (l) => l.trimLeft().startsWith('"') && l.contains(verdictClearToken))) {
        expect(line.contains('$verdictClearToken:'), false,
            reason: 'CLEAR example must not demand a quote: $line');
      }
    });
  });

  // The model
  // answered CLEAR on clarification questions because every TROUBLE example
  // was a "did not understand" phrasing. Two clarification examples teach
  // the shape; one ordinary content question anchored CLEAR keeps it from
  // learning "question = trouble".
  group('classifierPrompt clarification examples', () {
    final lines = classifierPrompt('irgendein Satz').split('\n');
    String? exampleFor(String sentence) {
      for (final l in lines) {
        if (l.trimLeft().startsWith('"$sentence"')) return l;
      }
      return null;
    }

    test('"Wie meinst du das?" is a TROUBLE example quoting itself', () {
      expect(exampleFor('Wie meinst du das?'),
          contains('$verdictTroubleToken: "Wie meinst du das?"'));
    });

    test('a confirmation check is a TROUBLE example quoting itself', () {
      expect(exampleFor('Du meinst die Übersetzung?'),
          contains('$verdictTroubleToken: "Du meinst die Übersetzung?"'));
    });

    test('an ordinary content question is a CLEAR example', () {
      final line = exampleFor('Wann kommst du morgen?');
      expect(line, isNotNull);
      expect(line, endsWith(verdictClearToken));
    });
  });

  group('classifierPrompt transcript bounding', () {
    test('short transcript embeds verbatim (no ellipsis)', () {
      const transcript = 'Hä? Was hast du gesagt?';
      final prompt = classifierPrompt(transcript);
      expect(prompt.contains('Sentence: "$transcript"'), true);
      expect(prompt.contains('…'), false);
    });

    test('transcript of exactly maxTranscriptChars embeds verbatim', () {
      final transcript = 'a' * maxTranscriptChars;
      final prompt = classifierPrompt(transcript);
      expect(prompt.contains('Sentence: "$transcript"'), true);
      expect(prompt.contains('…'), false);
    });

    test('over-long transcript keeps the last maxTranscriptChars, marked …',
        () {
      // A repetition-loop hallucination, 10 000 chars.
      final transcript = 'wie bitte ' * 1000;
      expect(transcript.length, greaterThan(maxTranscriptChars));

      final prompt = classifierPrompt(transcript);
      final kept = transcript.substring(transcript.length - maxTranscriptChars);

      expect(prompt.contains('…'), true);
      expect(prompt.contains('Sentence: "…$kept"'), true);
      // Exactly the tail is kept: boilerplate + the bounded transcript
      // (maxTranscriptChars chars) + the single ellipsis marker.
      expect(prompt.length, classifierPrompt('').length + maxTranscriptChars + 1);
    });

    test('50 000-char transcript can never overflow the token budget', () {
      // The whole point of the bound: a transcript of any length can never
      // fail a cycle on prompt size (the on-device `344 >= 256` failure).
      // The upper bound is derived from the constants in code — the fixed
      // boilerplate plus the bounded transcript (+1 for the leading …) —
      // not a hardcoded ceiling.
      final maxPromptLen = classifierPrompt('').length + maxTranscriptChars + 1;
      expect(classifierPrompt('x' * 50000).length, lessThanOrEqualTo(maxPromptLen));

      // …and that worst-case prompt sits under the 1024-token session
      // budget at the conservative 3 chars/token, leaving room for the
      // verdict reply.
      expect(maxPromptLen, lessThan(defaultLlmModel.maxTokens * 3));
    });
  });

  group('LlmModelSpec token budget', () {
    test('default maxTokens is 1024 (covers 60 s-chunk worst case)', () {
      expect(defaultLlmModel.maxTokens, 1024);
      expect(
        const LlmModelSpec(
          modelType: ModelType.gemma4,
          fileType: ModelFileType.litertlm,
          fileName: 'x',
        ).maxTokens,
        1024,
      );
    });
  });
}
