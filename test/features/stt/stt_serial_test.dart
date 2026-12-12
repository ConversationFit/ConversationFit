import 'dart:async';

import 'package:conversationfit/features/stt/stt_serial.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('SttSerialChain', () {
    test('runs work items FIFO across callers, never overlapping', () async {
      final chain = SttSerialChain();
      final order = <String>[];
      final gate1 = Completer<void>();

      // First item is held open; the second, submitted after, must not begin
      // until the first completes.
      final f1 = chain.run(() async {
        order.add('1-start');
        await gate1.future;
        order.add('1-end');
        return 1;
      });
      final f2 = chain.run(() async {
        order.add('2-start');
        order.add('2-end');
        return 2;
      });

      await Future<void>.delayed(Duration.zero);
      expect(order, ['1-start'],
          reason: 'item 2 must wait for item 1 to finish');

      gate1.complete();
      expect(await f1, 1);
      expect(await f2, 2);
      expect(order, ['1-start', '1-end', '2-start', '2-end']);
    });

    test('an error in one item does not break the chain', () async {
      final chain = SttSerialChain();

      final failing = chain.run(() async => throw StateError('boom'));
      final following = chain.run(() async => 'survived');

      await expectLater(failing, throwsA(isA<StateError>()));
      expect(await following, 'survived');
    });

    test('reentrant run executes inline instead of queueing', () async {
      final chain = SttSerialChain();
      final order = <String>[];

      final result = await chain.run(() async {
        order.add('outer-start');
        // Reentry on the same chain: must run inline right here, not wait on
        // the tail this very call holds (which would deadlock).
        final inner = await chain.run(() async {
          order.add('inner');
          return 'inner-value';
        });
        order.add('outer-end');
        return inner;
      }).timeout(const Duration(seconds: 5));

      expect(result, 'inner-value');
      expect(order, ['outer-start', 'inner', 'outer-end']);
    });

    test('a nested run on a DIFFERENT chain instance still queues', () async {
      final outer = SttSerialChain();
      final inner = SttSerialChain();
      final order = <String>[];
      final gate = Completer<void>();

      // Occupy `inner` with a held item so a nested `inner.run` from within an
      // `outer` work item is forced to queue (proving it did not mistake the
      // outer chain's zone marker for its own).
      final held = inner.run(() async {
        order.add('inner-held-start');
        await gate.future;
        order.add('inner-held-end');
        return 0;
      });
      await Future<void>.delayed(Duration.zero);

      final nested = outer.run(() async {
        order.add('outer-start');
        // Different instance → must queue behind `held`, not run inline.
        final v = await inner.run(() async {
          order.add('inner-nested');
          return 'nested';
        });
        order.add('outer-end');
        return v;
      });

      await Future<void>.delayed(Duration.zero);
      expect(order, ['inner-held-start', 'outer-start'],
          reason: 'the nested inner.run must wait for the held inner item');

      gate.complete();
      expect(await held, 0);
      expect(await nested, 'nested');
      expect(order, [
        'inner-held-start',
        'outer-start',
        'inner-held-end',
        'inner-nested',
        'outer-end',
      ]);
    });

    test('shared is a stable process-wide instance', () {
      expect(identical(SttSerialChain.shared, SttSerialChain.shared), true);
    });
  });
}
