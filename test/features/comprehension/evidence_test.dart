import 'package:conversationfit/features/comprehension/evidence.dart';
import 'package:conversationfit/features/comprehension/rule_classifier.dart';
import 'package:conversationfit/features/comprehension/transcript_reliability.dart';
import 'package:flutter_test/flutter_test.dart';

/// The mechanism that makes a TROUBLE verdict verifiable: the model must
/// quote the phrase it reacted to, that quote must actually occur in the
/// transcript, and the transcript text where it occurs must carry a
/// comprehension-trouble cue. Forgiving on FORM (the model re-types a phrase
/// it read), strict on EXISTENCE (an invented quote is not evidence) and
/// strict on MEANING (an arbitrary real phrase is not evidence either), with
/// meaning read off the transcript rather than off what the model typed.
void main() {
  const transcript =
      'Ich war gestern im Kino. Hä? Was hast du gesagt? Das habe ich nicht '
      'verstanden.';

  group('verifiedEvidence — accepts real quotes', () {
    test('verbatim quote', () {
      expect(verifiedEvidence('Was hast du gesagt?', transcript),
          'Was hast du gesagt?');
    });

    test('case differences tolerated', () {
      expect(verifiedEvidence('was hast du gesagt', transcript), isNotNull);
    });

    test('punctuation differences tolerated', () {
      expect(verifiedEvidence('Was hast du gesagt', transcript), isNotNull);
      expect(verifiedEvidence('"Was hast du gesagt?!"', transcript), isNotNull);
    });

    test('whitespace differences tolerated', () {
      expect(verifiedEvidence('Was   hast\ndu  gesagt', transcript), isNotNull);
    });

    test('returns the ORIGINAL quote, not the normalised form', () {
      // The stored evidence should read the way the model wrote it.
      expect(verifiedEvidence('WAS HAST DU GESAGT', transcript),
          'WAS HAST DU GESAGT');
    });

    test('short real cues still qualify', () {
      // The length floor must not exclude the genuine short trouble cues.
      expect(verifiedEvidence('Hä?', transcript), isNotNull);
    });
  });

  group('verifiedEvidence — rejects unsupported quotes', () {
    test('phrase absent from the transcript', () {
      // The whole point: a plausible-sounding invention is not evidence.
      expect(verifiedEvidence('Kannst du das wiederholen?', transcript), isNull);
    });

    test('empty and whitespace-only', () {
      expect(verifiedEvidence('', transcript), isNull);
      expect(verifiedEvidence('   \n ', transcript), isNull);
    });

    test('punctuation-only normalises to nothing', () {
      expect(verifiedEvidence('?!...', transcript), isNull);
    });

    test('below the minimum length', () {
      expect(minEvidenceChars, greaterThan(1));
      expect(verifiedEvidence('a', transcript), isNull);
    });

    test('empty transcript can support nothing', () {
      expect(verifiedEvidence('Was hast du gesagt?', ''), isNull);
    });
  });

  // The gap that let cue-less NUIs through: the quote
  // existed, so it passed, but nothing about it said the speaker had failed
  // to understand.
  group('verifiedEvidence — quote must carry a trouble cue', () {
    test('ordinary sentence from the transcript is not evidence', () {
      expect(verifiedEvidence('Ich war gestern im Kino', transcript), isNull);
    });

    test('a fragment of a cue-bearing clause IS evidence', () {
      // The fragment is judged on the clause it points at, which carries
      // a trouble cue.
      expect(verifiedEvidence('Das habe ich', transcript), isNotNull);
    });

    test('cue-bearing quote is still accepted verbatim', () {
      expect(
        verifiedEvidence('Das habe ich nicht verstanden.', transcript),
        'Das habe ich nicht verstanden.',
      );
    });

    test('non-speech annotation cannot be quoted as evidence', () {
      const annotated = 'Wir waren dort. * Stimmengewirr * Danach heim.';
      expect(verifiedEvidence('* Stimmengewirr *', annotated), isNull);
      expect(verifiedEvidence('Stimmengewirr', annotated), isNull);
    });

    test('a cue inside an annotated transcript still verifies', () {
      const annotated = '[Musik] Hä? Was hast du gesagt?';
      expect(verifiedEvidence('Was hast du gesagt?', annotated), isNotNull);
    });
  });

  // The cue is read off the TRANSCRIPT at the position the quote resolves to,
  // never off the quote the model re-typed. Judging the quote itself was wrong
  // in both directions: it invented interrogatives the speaker never asked,
  // and it discarded real ones whose punctuation the model dropped.
  group('verifiedEvidence: the cue is anchored in the transcript', () {
    test('a quote matching only inside a word is not evidence', () {
      // "Was?" resolves only inside "Etwas", where nobody asked anything.
      expect(
        verifiedEvidence('Was?', 'Etwas Neues war dabei. Wir gehen morgen.'),
        isNull,
      );
    });

    test('a mid-word match does not borrow the clause terminator either', () {
      // The trap the word-boundary rule closes: the "was" inside "Etwas" is
      // followed directly by the `?`, so a positional match alone would read
      // the clause as a bare interrogative.
      expect(verifiedEvidence('Was?', 'Etwas? Ja.'), isNull);
    });

    test('a quote without the question mark still verifies', () {
      // The model re-typed the phrase and dropped the `?`. The transcript did
      // not, and the transcript is what is judged.
      expect(
        verifiedEvidence('was', 'Er hat etwas gemurmelt. Was?'),
        'was',
      );
    });

    test('a later occurrence carries the verdict when the first cannot', () {
      // Two matches: one inside "Etwas", one that is the whole clause. Any
      // anchored occurrence carrying a cue is enough.
      expect(
        verifiedEvidence('Was?', 'Etwas Neues war dabei. Was?'),
        'Was?',
      );
    });

    test('a fragment is judged on the whole clause it points at', () {
      // A fragment can reach a cue further along its enclosing clause.
      expect(
        verifiedEvidence('Das habe ich', 'Das habe ich nicht verstanden.'),
        'Das habe ich',
      );
    });

    test('the configured cue lexicon is the one consulted', () {
      final custom = RuleClassifier(cues: const ['noch einmal bitte']);
      const spoken = 'Sag das noch einmal bitte. Hä?';
      expect(verifiedEvidence('noch einmal bitte', spoken, cues: custom),
          'noch einmal bitte');
      expect(verifiedEvidence('Hä?', spoken, cues: custom), isNull,
          reason: 'a default cue must not fire when the lexicon is overridden');
    });
  });

  // The extent judged is the TRANSCRIPT's clause, not the extent the model
  // chose to quote.
  // Anchoring on the quote plus whatever punctuation trailed it let a
  // one-word quote present itself as a bare interrogative the transcript
  // never contained.
  group('verifiedEvidence: the cue is judged on the enclosing clause', () {
    const ordinaryQuestion = 'Machst du auch so was?';

    test('a cue word lifted out of an ordinary question is not evidence', () {
      // The defect: "was" is followed directly by the `?` that ends a long
      // question, so the old fragment anchoring handed the cue matcher
      // "was?" and got back the interrogative nobody asked.
      expect(verifiedEvidence('was', ordinaryQuestion), isNull);
    });

    test('the ordinary question quoted in full is not evidence', () {
      expect(verifiedEvidence(ordinaryQuestion, ordinaryQuestion), isNull);
      expect(verifiedEvidence('so was', ordinaryQuestion), isNull);
    });

    test('a genuine bare trouble clause still passes, with or without its '
        'punctuation', () {
      // The clause rule must not cost the signal the system exists to find.
      // Both spellings of the quote resolve to the same transcript clause.
      expect(verifiedEvidence('Was?', 'Er hat genuschelt. Was?'), 'Was?');
      expect(verifiedEvidence('was', 'Er hat genuschelt. Was?'), 'was');
      expect(
        verifiedEvidence('Wie bitte?', 'Er hat genuschelt. Wie bitte?'),
        'Wie bitte?',
      );
      expect(
        verifiedEvidence('wie bitte', 'Er hat genuschelt. Wie bitte?'),
        'wie bitte',
      );
    });

    test('a quote spanning two clauses passes when either carries a cue', () {
      // The span is judged on every clause it overlaps and one is
      // enough. A quote WIDER than a clause genuinely contains that clause,
      // which is the opposite of the narrowing that caused the defect.
      expect(
        verifiedEvidence('Was? Ich gehe', 'Was? Ich gehe jetzt.'),
        'Was? Ich gehe',
      );
      // Cue clause first or second, the answer is the same.
      expect(
        verifiedEvidence('gemurmelt. Was', 'Er hat gemurmelt. Was?'),
        'gemurmelt. Was',
      );
      // Neither clause carries one, so the span carries none.
      expect(
        verifiedEvidence('so was? Ich gehe', 'Machst du auch so was? Ich '
            'gehe jetzt.'),
        isNull,
      );
    });

    test('a cue clause followed by an ordinary clause still passes', () {
      // The quote spans only the cue clause; the ordinary clause after it
      // must not dilute the verdict.
      expect(
        verifiedEvidence('Hä', 'Hä? Das Wetter ist heute schön.'),
        'Hä',
      );
    });

    test('the LLM path cannot find a cue the rule path does not see', () {
      // The composition invariant:
      // the rule path decides whether a cue is PRESENT, the LLM only
      // decides whether a present cue is a real breakdown. Fragment
      // anchoring broke it, because a quote could synthesise a clause the
      // window did not contain.
      //
      // The standalone-clause cue form ("sorry.") and whole-question-clause
      // cue ("bitte was?") reuse the same matchedCue mechanism,
      // so the same invariant is re-checked for them here rather than in a
      // second implementation.
      const cases = <(String, String)>[
        ('was', 'Machst du auch so was?'),
        ('was', 'Weißt du eigentlich noch was?'),
        ('was', 'Hast du sonst noch irgendwas gesehen? Ja, so was?'),
        ('so was', 'Sowas passiert. Machst du auch so was?'),
        ('was', 'Er hat etwas gemurmelt. Was?'),
        ('Das habe ich', 'Das habe ich nicht verstanden.'),
        ('Ich war gestern im Kino', transcript),
        ('sorry', 'Sorry, das weiß ich gerade nicht, lass mich nachsehen.'),
        ('Sorry', 'Ich war spät dran. Sorry. Der Bus kam nicht.'),
        ('bitte was', 'Bitte, was auch immer du kochen möchtest, ich helfe '
            'dir.'),
        ('bitte was', 'Ich habe nicht aufgepasst. Bitte was?'),
      ];
      final rules = RuleClassifier();
      for (final (quote, spoken) in cases) {
        if (verifiedEvidence(quote, spoken) == null) continue;
        expect(
          rules.classify(stripNonSpeechAnnotations(spoken)),
          isTrue,
          reason: 'evidence accepted "$quote" in "$spoken" but the rule '
              'classifier finds no cue in that window',
        );
      }
    });

    // The LLM path must not
    // accept the fragment shape that used to make the old unconstrained
    // `sorry` cue over-fire, mirroring the original defect this composition
    // invariant was built to close for `was?`.
    test('a hedge word lifted out of an unrelated clause is not evidence',
        () {
      expect(
        verifiedEvidence(
          'sorry',
          'Sorry, das weiß ich gerade nicht, lass mich nachsehen.',
        ),
        isNull,
      );
    });

    test('a bare hedge clause is still evidence', () {
      expect(
        verifiedEvidence('Sorry', 'Ich war spät dran. Sorry. Der Bus kam '
            'nicht.'),
        'Sorry',
      );
    });

    test('a standalone "bitte was?" is evidence, the same words in an '
        'ordinary sentence are not', () {
      expect(
        verifiedEvidence(
          'bitte was',
          'Ich habe nicht aufgepasst. Bitte was?',
        ),
        'bitte was',
      );
      expect(
        verifiedEvidence(
          'bitte was',
          'Bitte, was auch immer du kochen möchtest, ich helfe dir.',
        ),
        isNull,
      );
    });
  });


  // The cue kinds are
  // evidence the same way the existing ones are, judged on the transcript
  // clause, and the LLM path still cannot accept what the rule path rejects.
  group('verifiedEvidence: clarification cues', () {
    test('a quoted clarification question verifies', () {
      const t = 'Das ist der neue Plan. Wie meinst du das?';
      expect(verifiedEvidence('Wie meinst du das?', t), 'Wie meinst du das?');
      expect(verifiedEvidence('meinst du das', t), 'meinst du das');
    });
    test('a quoted prefix question verifies, with or without its "?"', () {
      const t = 'Ich hab es ihm gegeben. Du meinst die Übersetzung? Ja.';
      expect(
        verifiedEvidence('Du meinst die Übersetzung', t),
        'Du meinst die Übersetzung',
      );
      expect(verifiedEvidence('die Übersetzung?', t), 'die Übersetzung?');
    });
    test('an over-long prefix question is not evidence', () {
      const t = 'Du meinst den Zug um acht Uhr heute Abend?';
      expect(verifiedEvidence('Du meinst den Zug', t), isNull);
    });
    test('an ordinary content question is not evidence', () {
      const t = 'Wann kommst du morgen? Ich muss es wissen.';
      expect(verifiedEvidence('Wann kommst du morgen?', t), isNull);
    });
    test('a bare "Was?" split off its own question is not evidence', () {
      const t = 'Was? Was machst du morgen?';
      expect(RuleClassifier().classify(t), false);
      expect(verifiedEvidence('Was?', t), isNull);
      expect(verifiedEvidence('Was', t), isNull);
    });
    test('a bare "Was?" followed by a different clause is evidence', () {
      const t = 'Was? Das glaube ich nicht.';
      expect(verifiedEvidence('Was?', t), 'Was?');
    });
  });

  group('verifiedEvidence: interjection lead-in', () {
    test('the question behind a one-word lead-in verifies', () {
      const t = 'Das weiß ich nicht. Ja, was meinst du? Ich meine den Bus.';
      expect(verifiedEvidence('was meinst du', t), 'was meinst du');
    });
    test('the question behind a longer lead-in does not', () {
      const t = 'Ich weiß nicht, was meinst du? Sollen wir gehen?';
      expect(verifiedEvidence('was meinst du', t), isNull);
    });
  });
}
