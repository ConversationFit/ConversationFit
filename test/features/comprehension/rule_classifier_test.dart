import 'package:conversationfit/features/comprehension/rule_classifier.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final clf = RuleClassifier();

  group('RuleClassifier cue hits', () {
    test('"Hä? Was hast du gesagt?" → trouble', () {
      expect(clf.classify('Hä? Was hast du gesagt?'), true);
    });
    test('"Wie bitte?" → trouble', () {
      expect(clf.classify('Wie bitte?'), true);
    });
    test('"Sorry, ich konnte nichts hören." → trouble', () {
      expect(clf.classify('Sorry, ich konnte nichts hören.'), true);
    });
    test('"Kannst du das bitte wiederholen?" → trouble', () {
      expect(clf.classify('Kannst du das bitte wiederholen?'), true);
    });
    test('S3 finding: "Haie" (Whisper miss of "Hä") still hits', () {
      expect(clf.classify('Haie'), true);
    });
    test('S3 finding: "wieder holen" (split of "wiederholen") still hits',
        () {
      expect(clf.classify('Kannst du das wieder holen?'), true);
    });
  });

  group('RuleClassifier no-cue cases', () {
    test('"Das Wetter ist heute schön." → no trouble', () {
      expect(clf.classify('Das Wetter ist heute schön.'), false);
    });
    test('"Ja, ich verstehe dich klar." → no trouble', () {
      expect(clf.classify('Ja, ich verstehe dich klar.'), false);
    });
    test('"Wasser" must not match the "was?" cue (word boundary)', () {
      expect(clf.classify('Ich brauche Wasser.'), false);
    });
    test('empty transcript → no trouble', () {
      expect(clf.classify(''), false);
    });
  });

  // Cue repair: standalone
  // 'was' is removed — it fired on ordinary conversation — and replaced by the
  // interrogative 'was?'. These pin the boundary: a bare "what?" asked back
  // trips; the everyday "was" of "was ich meine" / "was du meinst" does not.
  group('RuleClassifier cue repair — bare "was" removed, "was?" kept', () {
    test('"weißt du was ich meine" → no trouble', () {
      expect(clf.classify('Weißt du was ich meine?'), false);
    });
    test('ordinary "was" in a statement → no trouble', () {
      expect(clf.classify('Ich weiß nicht, was du meinst.'), false);
    });
    test('interrogative "Was?" asked back → trouble', () {
      expect(clf.classify('Was?'), true);
    });
    test('"was hast du gesagt" (phrase cue) still → trouble', () {
      expect(clf.classify('Was hast du gesagt'), true);
    });
    test('"was?" matches only with the question mark, not bare "was"', () {
      expect(clf.classify('Na was'), false);
    });
  });

  // Interrogative cues match only as a WHOLE clause. A tail match can fire on
  // ordinary questions whose final word happens to be the cue word.
  group('RuleClassifier interrogative cues match whole clauses only', () {
    test('bare interrogative asked back still → trouble', () {
      expect(clf.classify('Was?'), true);
      expect(clf.classify('Ich war da. Was? Ach so.'), true);
    });
    test('ordinary question ending in the cue word → no trouble', () {
      expect(clf.classify('Machst du auch so was?'), false);
    });
    test('cue word merely in final position is not the trouble signal', () {
      expect(clf.classify('Und wer braucht so was?'), false);
      expect(clf.classify('Na, was?'), false);
    });
    test('phrase cues keep matching inside a longer clause', () {
      expect(clf.classify('Also, ich habe das nicht verstanden, sorry.'), true);
    });
  });

  // Repeated questions alone are not a trouble trigger:
  // back-to-back repetition can be a whisper hallucination signature.
  group('RuleClassifier does not treat repetition as trouble', () {
    test('repeated question with no cue → no trouble', () {
      expect(clf.classify('Was ist das? Was ist das?'), false);
    });
    test('repeated question still hits when it contains a real cue', () {
      // Unit semantics only: a cue in the text is a cue, and this classifier
      // has no opinion about repetition. A bare two-token interrogative
      // doubled and question-terminated is no longer read as
      // `transcript_unreliable` (it is a repair signal, not a
      // decoder loop), so in production this transcript now DOES reach a
      // classifier, this one, or the LLM (see
      // transcript_reliability_test.dart, "interrogative doublet
      // exemption").
      expect(clf.classify('Wie bitte? Wie bitte?'), true);
    });
    test('two different questions → no trouble', () {
      final empty = RuleClassifier(cues: const []);
      expect(empty.classify('Was machst du? Wann kommst du?'), false);
    });
    test('single question → no trouble', () {
      final empty = RuleClassifier(cues: const []);
      expect(empty.classify('Wann kommst du?'), false);
    });
  });

  group('RuleClassifier custom cues', () {
    test('configured cue list overrides defaults', () {
      final clf = RuleClassifier(cues: const ['noch einmal bitte']);
      expect(clf.classify('Noch einmal bitte!'), true);
      expect(clf.classify('Hä? Wie?'), false,
          reason: 'default cues should NOT fire when cues overridden');
    });
  });

  // An all-purpose hedge word
  // like "sorry" is real trouble vocabulary in general but not when it is one
  // word inside a larger clause about something unrelated. The interrogative
  // whole-clause rule is
  // generalized so a non-interrogative cue can be marked (trailing `.`) to
  // match only as a complete, standalone clause, the same way `was?` already
  // must be a complete question clause.
  group('RuleClassifier: an all-purpose hedge cue matches only its own clause',
      () {
    test('the hedge word mid-clause, about something unrelated, does not '
        'trip', () {
      expect(
        clf.classify('Sorry, das weiß ich gerade nicht, lass mich '
            'nachsehen.'),
        false,
      );
    });
    test('the hedge word as its own bare clause still trips', () {
      expect(clf.classify('Sorry.'), true);
      expect(clf.classify('Sorry?'), true);
      expect(clf.classify('Ich war spät dran. Sorry. Der Bus kam nicht.'),
          true);
    });
  });

  // The lexicon's "nicht
  // verstanden" is the past participle only. Present-tense first-person "I
  // don't understand [it]" was missing from the lexicon under any word order.
  group('RuleClassifier: present-tense first-person not-understanding phrase',
      () {
    test('"ich verstehe das nicht" trips', () {
      expect(clf.classify('Ich verstehe das nicht.'), true);
    });
    test('"ich verstehe es nicht" trips', () {
      expect(clf.classify('Ich verstehe es nicht.'), true);
    });

    // A bare "verstehe nicht" form can match ordinary relative clauses
    // rather than a first-person comprehension signal.
    test('"ich verstehe nicht, was/dass ..." does not trip', () {
      expect(clf.classify('Ich verstehe nicht, warum das so ist.'), false);
      expect(clf.classify('Ich verstehe nicht, was Sie meinen.'), false);
    });
  });

  // "bitte was?" ("excuse me,
  // what?") was missing; added as a whole-question-clause cue like "was?" and
  // "wie bitte?", NOT as an unconstrained substring, because "bitte" and
  // "was" also occur side by side in ordinary sentences for unrelated
  // reasons.
  group('RuleClassifier: standalone "bitte was?" matches only as a whole '
      'question clause', () {
    test('a bare "Bitte was?" trips', () {
      expect(clf.classify('Bitte was?'), true);
      expect(clf.classify('Ich habe nicht aufgepasst. Bitte was?'), true);
    });
    test('the same words in an ordinary sentence do not trip', () {
      expect(
        clf.classify(
          'Bitte, was auch immer du kochen möchtest, ich helfe dir.',
        ),
        false,
      );
    });
  });

  // Two candidate phrasings the
  // review surfaced were deliberately rejected. Pinned here so a future
  // change cannot silently reopen either hole.
  group('RuleClassifier: rejected candidate phrasings do not trip', () {
    test('a "you don\'t understand" phrasing addressed to someone else does '
        'not trip', () {
      expect(
        clf.classify('Du verstehst das nicht, es ist ganz anders gemeint.'),
        false,
      );
    });
    test('a generic "how does that work again?" phrasing does not trip', () {
      expect(clf.classify('Wie ging das nochmal mit den Punkten?'), false);
    });
  });

  // Bare interrogative cue: trips alone, not at the end of a question.
  group('RuleClassifier: bare interrogative cue', () {
    test('bare interrogative asked back still trips', () {
      expect(clf.classify('Was?'), true);
    });
    test('ordinary question ending in the cue word still does not trip', () {
      expect(clf.classify('Machst du auch so was?'), false);
    });
  });


  // A speaker who
  // asks back for the meaning or a repeat of what was said is a
  // not-understanding moment. Synthetic sentences only.
  group('RuleClassifier: clarification questions as whole question clauses',
      () {
    const bare = [
      'Was meinst du?',
      'Wie meinst du das?',
      'Was meinst du damit?',
      'Wie meinst du?',
      'Wie jetzt?',
      'Was war das?',
      'Wie war das?',
      'Bitte?',
      'Nochmal?',
      'Noch mal?',
      'Was, nochmal?',
      'Was meinste?',
      'Was meinst?',
      "Was meint's?",
      'Was meint?',
    ];
    for (final q in bare) {
      test('"$q" asked back after a statement trips', () {
        expect(clf.classify('Wir fahren um acht los. $q'), true);
      });
    }

    test('the same words inside a longer question do not trip', () {
      expect(clf.classify('Wie meinst du das Rezept zu kochen?'), false);
      expect(clf.classify('Was war das Beste am Urlaub?'), false);
      expect(clf.classify('Wie war das Wetter in Rom?'), false);
      expect(clf.classify('Kommst du bitte?'), false);
      expect(clf.classify('Was meinst du, sollen wir gehen?'), false);
    });

    test('the words as a statement do not trip', () {
      expect(clf.classify('Ich weiß, was du meinst.'), false);
      expect(clf.classify('Wie war das noch mal mit dem Termin.'), false);
    });
  });

  group('RuleClassifier: clarification standalone clauses', () {
    test('"Zu leise." as its own clause trips', () {
      expect(clf.classify('Zu leise. Sprich lauter.'), true);
    });
    test('"Nochmal bitte." as its own clause trips', () {
      expect(clf.classify('Nochmal bitte.'), true);
    });
    test('the same words inside a longer clause do not trip', () {
      expect(clf.classify('Das Radio ist zu leise für die Küche.'), false);
      expect(clf.classify('Mach das nochmal bitte ordentlich.'), false);
    });
  });

  group('RuleClassifier: clarification phrase cues', () {
    const phrases = [
      'Das hab ich nicht mitbekommen.',
      'Ich versteh dich nicht.',
      'Ich verstehe dich nicht, es rauscht.',
      'Ich hab dich nicht verstanden.',
      'Ich habe dich nicht verstanden.',
      'Ich hab dich akustisch nicht verstanden.',
      'Kannst du das nochmal sagen?',
      'Sag das nochmal, bitte.',
      'Kannst du mir das bitte nochmal sagen?',
    ];
    for (final p in phrases) {
      test('"$p" trips', () {
        expect(clf.classify('Moment. $p'), true);
      });
    }
  });

  // A question clause that STARTS with a confirmation-check prefix
  // and stays short is the speaker checking what they heard.
  group('RuleClassifier: prefix-question cue (confirmation check)', () {
    test('"Du meinst die Übersetzung?" trips and reports the prefix cue', () {
      expect(clf.matchedCue('Du meinst die Übersetzung?'), 'du meinst ...?');
    });
    test('"Meinst du den roten Wagen?" trips', () {
      expect(clf.classify('Meinst du den roten Wagen?'), true);
    });
    test('"Also du meinst morgen?" trips', () {
      expect(clf.classify('Ah, gut. Also du meinst morgen?'), true);
    });
    test('the bare prefix as a question trips', () {
      expect(clf.classify('Du meinst?'), true);
    });
    test('exactly the token cap trips', () {
      // 8 tokens.
      expect(
        clf.classify('Du meinst den Zug um acht Uhr heute?'),
        true,
      );
    });
    test('one token over the cap does not trip', () {
      // 9 tokens.
      expect(
        clf.classify('Du meinst den Zug um acht Uhr heute Abend?'),
        false,
      );
    });
    test('a statement with the prefix does not trip', () {
      expect(clf.classify('Du meinst die Übersetzung.'), false);
    });
    test('the prefix words later in the question do not trip', () {
      expect(clf.classify('Was du meinst, ist das der Bus?'), false);
      expect(clf.classify('Das meinst du nicht ernst?'), false);
    });
    test('the prefix must end on a word boundary', () {
      expect(clf.classify('Du meinstens das?'), false);
    });
    test('a prefix cue written without the question mark is rejected', () {
      expect(
        () => RuleClassifier(cues: ['du meinst ...']).classify('Du meinst?'),
        throwsArgumentError,
      );
    });
  });

  // Base STT sometimes cuts a bare one-word question out of a
  // longer question ("Was? Was machst du morgen?"). A bare one-word
  // interrogative cue does not fire when the clause right after it starts
  // with the same word.
  group('RuleClassifier: split-question guard for one-word interrogatives',
      () {
    test('a bare "Was?" split off its own question does not trip', () {
      expect(clf.classify('Was? Was machst du morgen?'), false);
    });
    test('the guard holds for "Wie?" and "Bitte?" too', () {
      expect(
        RuleClassifier(cues: ['wie?']).classify('Wie? Wie spät ist es jetzt?'),
        false,
      );
      expect(clf.classify('Bitte? Bitte nimm den Schirm mit.'), false);
    });
    test('the guard is case and punctuation tolerant', () {
      expect(clf.classify('WAS? was, machst du morgen'), false);
    });
    test('a bare "Was?" followed by a different clause still trips', () {
      expect(clf.classify('Was? Das glaube ich nicht.'), true);
    });
    test('a bare "Was?" at the end of the window still trips', () {
      expect(clf.classify('Ich komme morgen. Was?'), true);
    });
    test('a doubled bare "Was? Was?" still trips on its second clause', () {
      expect(clf.classify('Was? Was?'), true);
    });
    test('a multi-word interrogative cue is not guarded', () {
      expect(clf.classify('Wie jetzt? Wie jetzt kommst du?'), true);
    });
  });

  // A one-word interjection joined by a comma ("Hä, was meinst
  // du?") does not change the question, and speech-to-text writes the
  // colloquial "Was meint's?" or drops the pronoun. Longer lead-ins still
  // make it a different question.
  group('RuleClassifier: interjection lead-in before a whole-clause cue', () {
    test('"Hä, was meinst du?" trips on the question itself', () {
      expect(
        RuleClassifier(cues: ['was meinst du?']).matchedCue(
          'Das weiß ich nicht. Hä, was meinst du?',
        ),
        'was meinst du?',
      );
    });
    test('"Ja, was meint?" trips', () {
      expect(clf.classify('Wir sehen das morgen. Ja, was meint?'), true);
    });
    test('two one-word lead-ins still trip', () {
      expect(clf.classify('Moment, hä, wie meinst du das?'), true);
    });
    test('a lead-in applies to the prefix-question kind too', () {
      expect(clf.classify('Ja, du meinst die Übersetzung?'), true);
    });
    test('a lead-in of more than one word is a different question', () {
      expect(clf.classify('Ich weiß nicht, was meinst du?'), false);
      expect(clf.classify('Und dann, was war das?'), false);
    });
    test('a lead-in does not rescue a longer question', () {
      expect(clf.classify('Ja, was meinst du zum Essen?'), false);
    });
    test('a one-word cue takes no lead-in', () {
      expect(clf.classify('Na, was?'), false);
      expect(clf.classify('Ja, bitte?'), false);
    });
  });

  // A bare "Wie?" can ask for details rather than a repeat, so it
  // is not a cue.
  group('RuleClassifier: bare "Wie?" is not a cue', () {
    test('"Wie?" asked after news does not trip', () {
      expect(clf.classify('Er hat den Job bekommen. Wie?'), false);
    });
  });
}
