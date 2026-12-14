import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_hbb/utils/window_layout_poc.dart';

void main() {
  test('physical virtual desktop rectangle preserves negative coordinates', () {
    final value = {'x': -1200, 'y': -400, 'width': 800, 'height': 600};
    expect(parsePocRect(value), const Rect.fromLTWH(-1200, -400, 800, 600));
    expect(pocRect(parsePocRect(value)), value);
  });

  test('invalid sizes and fractional coordinates are rejected', () {
    for (final value in [
      {'x': 0, 'y': 0, 'width': -1, 'height': 600},
      {'x': 0.5, 'y': 0, 'width': 800, 'height': 600},
      {'x': double.infinity, 'y': 0, 'width': 800, 'height': 600},
    ]) {
      expect(() => parsePocRect(value), throwsFormatException);
    }
  });
}
