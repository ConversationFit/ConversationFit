import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

/// The app ships its own launcher icon and launch screen.
void main() {
  const res = 'android/app/src/main/res';

  test('adaptive icon with a monochrome layer', () {
    final xml =
        File('$res/mipmap-anydpi-v26/ic_launcher.xml').readAsStringSync();
    expect(xml, contains('@color/ic_launcher_background'));
    expect(xml, contains('<foreground android:drawable="@drawable/'
        'ic_launcher_foreground"'));
    expect(xml, contains('<monochrome'));
    expect(File('$res/drawable/ic_launcher_foreground.xml').readAsStringSync(),
        contains('android:pathData'));
  });

  test('a bitmap in every launcher density, sized for it', () {
    const sizes = {
      'mdpi': 48,
      'hdpi': 72,
      'xhdpi': 96,
      'xxhdpi': 144,
      'xxxhdpi': 192,
    };
    for (final MapEntry(key: density, value: size) in sizes.entries) {
      final bytes =
          File('$res/mipmap-$density/ic_launcher.png').readAsBytesSync();
      final header = ByteData.sublistView(bytes, 16, 24);
      expect(header.getUint32(0), size, reason: density);
      expect(header.getUint32(4), size, reason: density);
    }
  });

  test('launch screens centre the icon', () {
    for (final dir in ['drawable', 'drawable-v21']) {
      final xml = File('$res/$dir/launch_background.xml').readAsStringSync();
      expect(xml, contains('android:src="@mipmap/ic_launcher"'), reason: dir);
      expect(xml, isNot(contains('<!-- <item>')), reason: dir);
    }
  });
}
