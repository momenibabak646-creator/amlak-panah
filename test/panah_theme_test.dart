import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:amlak_panah/panah_theme.dart';

void main() {
  test('Panah theme uses dark surfaces and gold accents', () {
    final theme = PanahTheme.dark();

    expect(theme.brightness, Brightness.dark);
    expect(theme.scaffoldBackgroundColor, PanahTheme.background);
    expect(theme.cardColor, PanahTheme.surface);
    expect(theme.colorScheme.primary, PanahTheme.gold);
    expect(theme.colorScheme.onSurface, PanahTheme.foreground);
    expect(theme.appBarTheme.backgroundColor, const Color(0xFF141414));
    expect(theme.navigationBarTheme.backgroundColor, const Color(0xFF141414));
    expect(theme.inputDecorationTheme.fillColor, PanahTheme.field);
  });
}
