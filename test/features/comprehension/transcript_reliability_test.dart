import 'package:conversationfit/features/comprehension/transcript_reliability.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('stripNonSpeechAnnotations', () {
    test('removes bracketed sound events', () {
      expect(
        stripNonSpeechAnnotations('[Musik] Wir waren in der Stadt.'),
        'Wir waren in der Stadt.',
      );
    });
    test('removes asterisked sound events', () {
      expect(
        stripNonSpeechAnnotations('* Stimmengewirr * Wir waren dort.'),
        'Wir waren dort.',
      );
    });
    test('removes parenthesised sound events', () {
      expect(
        stripNonSpeechAnnotations('(Applaus) Danke schön.'),
        'Danke schön.',
      );
    });
    test('removes a repeated annotation run entirely', () {
      expect(stripNonSpeechAnnotations('[Muah] [Muah] [Muah]'), '');
    });
    test('leaves ordinary speech untouched', () {
      const plain = 'Das Wetter ist heute schön.';
      expect(stripNonSpeechAnnotations(plain), plain);
    });
    test('collapses the whitespace an removed span leaves behind', () {
      expect(
        stripNonSpeechAnnotations('Wir waren [Musik] in der Stadt.'),
        'Wir waren in der Stadt.',
      );
    });
  });

  group('hasRepetitionLoop', () {
    test('back-to-back identical interrogatives are a loop', () {
      expect(hasRepetitionLoop('Was ist das? Was ist das?'), true);
    });
    test('back-to-back identical statements are a loop', () {
      expect(hasRepetitionLoop('Ich gehe jetzt. Ich gehe jetzt.'), true);
    });
    test('the same phrase with speech between it is not a loop', () {
      expect(
        hasRepetitionLoop(
          'Ich gehe jetzt. Das Wetter ist schön. Ich gehe jetzt.',
        ),
        false,
      );
    });
    test('a single clause is not a loop', () {
      expect(hasRepetitionLoop('Ich gehe jetzt.'), false);
    });
    test('ordinary varied speech is not a loop', () {
      expect(
        hasRepetitionLoop('Wir waren in der Stadt. Danach sind wir heim.'),
        false,
      );
    });
    test('empty text is not a loop', () {
      expect(hasRepetitionLoop(''), false);
      expect(hasRepetitionLoop('   '), false);
    });
    test('a one-character repeat is below the floor', () {
      expect(hasRepetitionLoop('a? a?'), false);
    });
    // A question-terminated doublet ("Hä? Hä?") is exempted, see the
    // doublet-exemption group below. This asserts the floor still applies to
    // the non-exempt (statement) form.
    test('the shortest genuine cue still counts as a clause', () {
      expect(hasRepetitionLoop('Hä. Hä.'), true);
    });
    // Not a bare interrogative doublet (three tokens), so the exemption
    // below does not apply and the case-formatting difference is still
    // caught.
    test('repetition is detected across formatting differences', () {
      expect(hasRepetitionLoop('was ist los? Was ist los?'), true);
    });
  });

  // A decoder in a loop does not reliably punctuate what it repeats, so the
  // repetition check splits finer than a sentence terminator. The risk this
  // opens is ordinary German, which is full of commas.
  group('hasRepetitionLoop: separators below the sentence terminator', () {
    test('a comma-separated loop is a loop', () {
      expect(hasRepetitionLoop('wie bitte, wie bitte, wie bitte'), true);
    });
    test('a newline-separated loop is a loop', () {
      expect(hasRepetitionLoop('Ich gehe jetzt\nIch gehe jetzt'), true);
    });
    test('a semicolon-separated loop is a loop', () {
      expect(hasRepetitionLoop('Das war es; das war es'), true);
    });
    test('an ordinary sentence with commas is not a loop', () {
      expect(
        hasRepetitionLoop(
          'Ich habe Brot, Milch und Eier gekauft, weil wir nichts mehr hatten.',
        ),
        false,
      );
    });
    test('a comma list of different items is not a loop', () {
      expect(hasRepetitionLoop('Rot, gelb, grün, blau.'), false);
    });
  });

  // hasRepetitionLoop compares
  // IMMEDIATELY adjacent clauses only, so a period-N loop (N > 1 clause)
  // passes THIS function. hasPeriodicRepetitionLoop catches that cycle.
  group('hasRepetitionLoop: documented limitation', () {
    test('a longer-period loop (cycle of 3 distinct clauses) is not '
        'detected', () {
      const cycle = 'Der Zug kommt gleich. Wirklich? Das kann nicht sein. ';
      final loopingHallucination = cycle * 4;
      expect(hasRepetitionLoop(loopingHallucination), false,
          reason: 'documented gap: only immediately-adjacent identical '
              'clauses are caught, not a repeating cycle longer than one '
              'clause');
    });

    test('the same period-3 shape, with a genuine cue in the repeated '
        'cycle, is ALSO not detected (why the gap is not closed)', () {
      const cycle = 'Kannst du das wiederholen? Wie bitte? Ich habe nichts '
          'gehört. ';
      final loopingHallucination = cycle * 3;
      expect(hasRepetitionLoop(loopingHallucination), false,
          reason: 'the true-detection counterexample: '
              'identical loop shape to the previous case, so no '
              'cycle-length or repeat-count threshold can catch one '
              'without catching the other');
    });
  });

  // The clause rule above can
  // only see repeats the decoder delimited. A whisper model stuck on
  // low-information audio often emits the same short token pattern over and
  // over with no punctuation at all. This sibling rule
  // catches that shape and nothing wider: BOTH a repeat count of at least
  // minConsecutiveTokenRepeats AND a coverage of at least
  // minTokenRepeatCoveragePercent of the window's tokens are required.
  group('hasUnpunctuatedRepetitionLoop', () {
    test('a four-token phrase repeated four times with no punctuation is a '
        'loop', () {
      const pattern = 'ich habe nichts gehört ';
      expect(hasUnpunctuatedRepetitionLoop(pattern * 4), true);
    });

    test('a single token repeated six times is a loop', () {
      expect(
        hasUnpunctuatedRepetitionLoop('genau genau genau genau genau genau'),
        true,
      );
    });

    test('the clause rule does not see these, which is why the sibling '
        'exists', () {
      const pattern = 'ich habe nichts gehört ';
      expect(hasRepetitionLoop(pattern * 4), false);
      expect(
        hasRepetitionLoop('genau genau genau genau genau genau'),
        false,
      );
    });

    // Repeat-count boundary. Three consecutive repeats is ordinary German
    // emphasis; four is the floor this rule starts at.
    test('the same phrase repeated only three times is not a loop', () {
      const pattern = 'ich habe nichts gehört ';
      expect(hasUnpunctuatedRepetitionLoop(pattern * 3), false);
    });

    // Coverage boundary, pinned from both sides on the same repeated phrase.
    // Ten of sixteen tokens is 62 percent and above the threshold; ten of
    // seventeen is 58 percent and below it.
    test('repeats covering more than the threshold are a loop', () {
      expect(
        hasUnpunctuatedRepetitionLoop(
          'Der Bus war heute sehr spät '
          'wie bitte wie bitte wie bitte wie bitte wie bitte',
        ),
        true,
      );
    });

    test('the same repeats with one more word of context are not a loop', () {
      expect(
        hasUnpunctuatedRepetitionLoop(
          'Der Bus war heute wieder sehr spät '
          'wie bitte wie bitte wie bitte wie bitte wie bitte',
        ),
        false,
      );
    });

    // A cue phrase repeated inside otherwise varied speech must not be
    // suppressed as a decoder loop.
    test('a genuine cue phrase repeated inside varied speech is NOT '
        'suppressed', () {
      const transcript = 'Wir wollten uns gestern am Bahnhof treffen '
          'wie bitte wie bitte wie bitte '
          'und dann sind wir doch noch zusammen essen gegangen';
      expect(hasUnpunctuatedRepetitionLoop(transcript), false,
          reason: 'the repeats cover well under the coverage threshold, so '
              'the window is varied speech carrying a cue, not a loop');
      expect(hasAnyRepetitionLoop(transcript), false);
    });

    test('a stray single character repeating is below the same floor the '
        'clause rule applies', () {
      expect(hasUnpunctuatedRepetitionLoop('a a a a a a'), false);
    });

    test('the shortest genuine cue still clears the floor', () {
      expect(hasUnpunctuatedRepetitionLoop('hä hä hä hä'), true);
    });

    test('ordinary varied speech is not a loop', () {
      expect(
        hasUnpunctuatedRepetitionLoop(
          'Wir waren gestern in der Stadt und haben Brot und Milch gekauft',
        ),
        false,
      );
    });

    test('empty text is not a loop', () {
      expect(hasUnpunctuatedRepetitionLoop(''), false);
      expect(hasUnpunctuatedRepetitionLoop('   '), false);
    });
  });

  // The predicate every gate call site uses. Neither rule is reachable alone
  // from the dispatcher, so a window is unreliable when either one fires.
  group('hasAnyRepetitionLoop', () {
    test('fires on a delimited clause repeat', () {
      expect(hasAnyRepetitionLoop('Was ist das? Was ist das?'), true);
    });

    test('fires on an undelimited token repeat', () {
      expect(hasAnyRepetitionLoop('ich habe nichts gehört ' * 4), true);
    });

    test('leaves ordinary speech alone', () {
      expect(
        hasAnyRepetitionLoop(
          'Wir waren in der Stadt. Danach sind wir heim.',
        ),
        false,
      );
    });
  });

  // This period-N clause cycle is too long for the token-pattern cap. The
  // periodic rule treats a qualifying sentence repeated at least
  // minPeriodicSentenceRepeats times as unreliable, even when it carries a cue.
  group('the period-N clause cycle', () {
    test('a cycle of three distinct clauses repeated six times is detected',
        () {
      const cycle = 'Der Zug kommt gleich. Wirklich? Das kann nicht sein. ';
      expect(hasUnpunctuatedRepetitionLoop(cycle * 6), false);
      expect(hasPeriodicRepetitionLoop(cycle * 6), true);
      expect(hasAnyRepetitionLoop(cycle * 6), true);
    });

    test('the same shape carrying a genuine cue is also detected', () {
      const cycle = 'Kannst du das wiederholen? Wie bitte? Ich habe nichts '
          'gehört. ';
      expect(hasUnpunctuatedRepetitionLoop(cycle * 6), false);
      expect(hasAnyRepetitionLoop(cycle * 6), true);
    });

    test('the same cycle repeated five times is not a loop', () {
      const cycle = 'Kannst du das wiederholen? Wie bitte? Ich habe nichts '
          'gehört. ';
      expect(hasAnyRepetitionLoop(cycle * 5), false);
    });
  });

  // A listener's short
  // question said twice is a repair signal, not a decoder loop. Exempted from
  // hasRepetitionLoop only when the run repeats EXACTLY twice, the clause has
  // at most maxInterrogativeDoubletTokens tokens, and BOTH occurrences are
  // question-terminated in the raw transcript. Every other shape (three or
  // more repeats, a longer clause, a non-question terminator) is still a
  // loop.
  group('hasRepetitionLoop: interrogative doublet exemption', () {
    test('a bare interrogative doubled and question-terminated is not a '
        'loop', () {
      expect(hasRepetitionLoop('Was? Was?'), false);
    });

    // A statement, doubled bare interrogative and continuation can be a
    // normal exchange rather than a decoder loop.
    test('a doubled interrogative inside a longer exchange is not a loop',
        () {
      expect(
        hasRepetitionLoop(
          'Ich muss jetzt los. Was? Was? Sag mir das noch mal.',
        ),
        false,
      );
    });

    test('three repeats of the same bare interrogative is still a loop', () {
      expect(hasRepetitionLoop('Was? Was? Was?'), true);
    });

    test('a non-question doublet is still a loop, regardless of length', () {
      expect(hasRepetitionLoop('Ja. Ja.'), true);
    });

    test('a two-token interrogative doubled and question-terminated is not '
        'a loop', () {
      expect(hasRepetitionLoop('Wie bitte? Wie bitte?'), false);
    });

    test('a three-token interrogative doubled is still a loop (over the '
        'token cap)', () {
      expect(hasRepetitionLoop('Was denn jetzt? Was denn jetzt?'), true);
    });

    test('a doublet whose second occurrence is not question-terminated is '
        'still a loop', () {
      expect(hasRepetitionLoop('Was? Was.'), true);
    });

    test('the exemption does not widen hasAnyRepetitionLoop beyond '
        'hasRepetitionLoop', () {
      expect(hasAnyRepetitionLoop('Was? Was?'), false);
      expect(hasAnyRepetitionLoop('Wie bitte? Wie bitte?'), false);
    });
  });

  // A transcript with
  // more words than the detected speech could plausibly contain is a decode
  // failure (a decoder emitting far more text than the audio supports), not
  // evidence about the speaker. Reliability signal only; never a cue.
  group('hasImplausibleWordRate', () {
    String wordsOf(int n) => List.generate(n, (i) => 'wort$i').join(' ');

    test('exactly at the ceiling is not flagged', () {
      // 20 words in 1 s is exactly maxWordsPerSpeechSecond: 20 * 1000 is not
      // GREATER than 20 * 1000, so this is the boundary that must stay clear.
      expect(
        hasImplausibleWordRate(wordsOf(20), const Duration(seconds: 1)),
        false,
      );
    });

    test('one word over the ceiling is flagged', () {
      expect(
        hasImplausibleWordRate(wordsOf(21), const Duration(seconds: 1)),
        true,
      );
    });

    test('null detected speech never flags (fail open, no measurement)', () {
      expect(hasImplausibleWordRate(wordsOf(1000), null), false);
    });

    test('zero detected speech never flags (fail open, no measurement)', () {
      expect(
        hasImplausibleWordRate(wordsOf(1000), Duration.zero),
        false,
      );
    });

    test('a negative detected speech never flags (defensive, unreachable in '
        'production)', () {
      expect(
        hasImplausibleWordRate(wordsOf(1000), const Duration(seconds: -1)),
        false,
      );
    });

    // Integer-millisecond boundary, pinned from both sides on the same word
    // count: 21 words over 1050 ms is exactly 20 words/s (21 * 1000 == 20 *
    // 1050, not GREATER), and 21 words over 1049 ms crosses it.
    test('the integer-millisecond boundary is exact', () {
      expect(
        hasImplausibleWordRate(wordsOf(21), const Duration(milliseconds: 1050)),
        false,
      );
      expect(
        hasImplausibleWordRate(wordsOf(21), const Duration(milliseconds: 1049)),
        true,
      );
    });

    test('an ordinary rate over a longer window is not flagged', () {
      expect(
        hasImplausibleWordRate(
          'Wir waren gestern in der Stadt und haben Brot gekauft',
          const Duration(seconds: 5),
        ),
        false,
      );
    });
  });

  group('normalizeWithSourceIndex', () {
    test('agrees with the plain form and maps every character back', () {
      const samples = [
        'Was hast du gesagt?',
        '  Hä?  Wie   bitte? ',
        'Etwas Neues war dabei. Wir gehen morgen.',
        '',
        '?!...',
      ];
      for (final s in samples) {
        final indexed = normalizeWithSourceIndex(s);
        expect(indexed.text, normalizeForMatching(s), reason: s);
        expect(indexed.sourceIndex.length, indexed.text.length, reason: s);
        for (var i = 0; i < indexed.text.length; i++) {
          final source = s[indexed.sourceIndex[i]].toLowerCase();
          // A kept character maps to itself; a collapsed separator run maps to
          // the character that ended it.
          expect(indexed.text[i] == ' ' || indexed.text[i] == source, isTrue,
              reason: '$s at $i');
        }
      }
    });
  });


  // A decoder loop
  // whose repeating unit is a whole sentence with an internal comma never
  // yields two equal NEIGHBOURS under the comma split (A,B,A,B), and its
  // token pattern is longer than the undelimited rule's cap. Two structural
  // shapes close that hole while keeping five repetitions below the sentence
  // threshold.
  group('hasPeriodicRepetitionLoop', () {
    String spaced(String sentence, int times) => List.generate(
          times,
          (i) => '$sentence Satz Nummer $i ist anders.',
        ).join(' ');

    test('the thresholds are the documented ones', () {
      expect(minPeriodicSentenceTokens, 3);
      expect(minPeriodicSentenceRepeats, 6);
      expect(minPeriodicPairRepeats, 4);
    });

    test('one sentence with an internal comma repeated is a loop', () {
      const s = 'Wir gehen morgen, wenn es nicht regnet, in den Park. ';
      expect(hasRepetitionLoop(s * 6), false,
          reason: 'the adjacent rule sees A,B,C,A,B,C only');
      expect(hasPeriodicRepetitionLoop(s * 6), true);
      expect(hasAnyRepetitionLoop(s * 6), true);
    });

    test('a sentence seen six times, never adjacent, is a loop', () {
      expect(hasPeriodicRepetitionLoop(spaced('Der Bus fährt.', 6)), true);
    });

    test('the same sentence seen five times is not a loop', () {
      expect(hasPeriodicRepetitionLoop(spaced('Der Bus fährt.', 5)), false);
      expect(hasAnyRepetitionLoop(spaced('Der Bus fährt.', 5)), false);
    });

    test('a one-token sentence recurring is ordinary speech', () {
      expect(hasPeriodicRepetitionLoop(spaced('Ja.', 8)), false);
    });

    test('a two-token sentence recurring is ordinary speech', () {
      expect(hasPeriodicRepetitionLoop(spaced('Wie bitte?', 8)), false);
    });

    test('an unterminated tail counts as a sentence', () {
      expect(
        hasPeriodicRepetitionLoop('${'Das ist gut. ' * 5}Das ist gut'),
        true,
      );
    });

    test('an alternating clause pair repeating four times is a loop', () {
      const pair = 'ich gehe heute nach hause, weil es spät ist, ';
      expect(hasRepetitionLoop(pair * 4), false);
      expect(hasPeriodicRepetitionLoop(pair * 4), true);
    });

    test('an alternating clause pair repeating three times is not a loop',
        () {
      const pair = 'ich gehe heute nach hause, weil es spät ist, ';
      expect(hasPeriodicRepetitionLoop('${pair * 3}und dann schlafe ich'),
          false);
    });

    test('an alternating pair of one-token clauses is ordinary speech', () {
      expect(hasPeriodicRepetitionLoop('ja, nein, ' * 6), false);
    });

    test('ordinary varied speech is not a loop', () {
      expect(
        hasPeriodicRepetitionLoop(
          'Ich war gestern im Kino, der Film war lang. Danach sind wir '
          'essen gegangen. Das Essen war gut, aber teuer. Morgen gehe ich '
          'arbeiten.',
        ),
        false,
      );
    });

    test('the interrogative doublet exemption still holds', () {
      expect(hasAnyRepetitionLoop('Was? Was?'), false);
      expect(hasAnyRepetitionLoop('Wie bitte? Wie bitte?'), false);
    });

    test('empty text is not a loop', () {
      expect(hasPeriodicRepetitionLoop(''), false);
    });
  });
}
