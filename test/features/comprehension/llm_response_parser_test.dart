import 'package:conversationfit/features/comprehension/llm_response_parser.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('parseLlmResponse — protocol tokens', () {
    test('"TROUBLE" → trouble=true', () {
      final r = parseLlmResponse(verdictTroubleToken);
      expect(r.unparseable, false);
      expect(r.trouble, true);
    });
    test('"CLEAR" → trouble=false', () {
      final r = parseLlmResponse(verdictClearToken);
      expect(r.unparseable, false);
      expect(r.trouble, false);
    });
    test('case-insensitive', () {
      expect(parseLlmResponse('trouble').trouble, true);
      expect(parseLlmResponse('Clear').trouble, false);
    });
    test('leading whitespace tolerated', () {
      expect(parseLlmResponse('  \n TROUBLE').trouble, true);
    });
    test('leading quote / markdown emphasis tolerated', () {
      expect(parseLlmResponse('"TROUBLE"').trouble, true);
      expect(parseLlmResponse('**CLEAR**').trouble, false);
    });
    test('token followed by trailing text still parses', () {
      expect(parseLlmResponse('TROUBLE, the speaker asks again.').trouble, true);
    });
  });

  group('parseLlmResponse — tolerant inbound', () {
    // We never ASK for these forms. Discarding one costs a silent
    // fall-through to the rule classifier, which is the bug this protocol
    // change exists to remove — so the parser is deliberately more
    // permissive than the prompt.
    test('natural-language English yes/no resolves', () {
      expect(parseLlmResponse('Yes').trouble, true);
      expect(parseLlmResponse('No').trouble, false);
    });
    test('legacy German yes/no resolves', () {
      expect(parseLlmResponse('Ja').trouble, true);
      expect(parseLlmResponse('Nein').trouble, false);
    });
    test('one leading label prefix is stripped and re-parsed', () {
      expect(parseLlmResponse('Answer: TROUBLE').trouble, true);
      expect(parseLlmResponse('Verdict: CLEAR').trouble, false);
    });
  });

  group('parseLlmResponse — unparseable (conservative)', () {
    test('empty string', () {
      expect(parseLlmResponse('').unparseable, true);
    });
    test('whitespace and punctuation only', () {
      expect(parseLlmResponse('  ** "" \n ').unparseable, true);
    });
    test('refusal / unrelated text', () {
      expect(parseLlmResponse('Ich kann nicht antworten.').unparseable, true);
    });
    test('ambiguous "Vielleicht ja"', () {
      expect(parseLlmResponse('Vielleicht ja').unparseable, true);
    });
    test('"Not sure" is a hedge, not a NO', () {
      // A prefix match on NO must not read this as a verdict.
      expect(parseLlmResponse('Not sure').unparseable, true);
    });
    test('"Nothing to report" is a hedge, not a NO', () {
      expect(parseLlmResponse('Nothing to report').unparseable, true);
    });
    test('a sentence ending in a colon is not treated as a label', () {
      // Label stripping is bounded to a short label so a
      // hedged sentence cannot have its qualifier stripped away, leaving
      // a bare token behind to misparse.
      expect(
        parseLlmResponse('I am really not sure about this: TROUBLE')
            .unparseable,
        true,
      );
    });
  });

  group('parseLlmResponse — quoted evidence', () {
    test('TROUBLE with a straight-quoted phrase yields the quote', () {
      final r = parseLlmResponse('TROUBLE: "was hast du gesagt"');
      expect(r.trouble, true);
      expect(r.evidence, 'was hast du gesagt');
    });

    test('typographic quotes are accepted', () {
      // The model uses German typographic quotes on German text.
      expect(parseLlmResponse('TROUBLE: \u201Ewas hast du gesagt\u201C').evidence,
          'was hast du gesagt');
      expect(parseLlmResponse('TROUBLE: \u00ABwie bitte\u00BB').evidence, 'wie bitte');
      expect(parseLlmResponse("TROUBLE: 'wie bitte'").evidence, 'wie bitte');
    });

    test('unquoted remainder after the colon is taken as the candidate', () {
      // Deliberate leniency: verification is what protects us,
      // not the model's quoting discipline.
      expect(parseLlmResponse('TROUBLE: was hast du gesagt').evidence,
          'was hast du gesagt');
    });

    test('bare TROUBLE has no evidence', () {
      final r = parseLlmResponse('TROUBLE');
      expect(r.trouble, true);
      expect(r.evidence, isNull);
    });

    test('CLEAR never carries evidence', () {
      final r = parseLlmResponse('CLEAR');
      expect(r.trouble, false);
      expect(r.evidence, isNull);
    });

    test('unparseable carries no evidence', () {
      expect(parseLlmResponse('Not sure').evidence, isNull);
    });
  });
}
