import 'package:flutter/material.dart';

/// Dark black-and-gold visual system for the Panah real-estate office.
abstract final class PanahTheme {
  static const gold = Color(0xFFB58A35);
  static const lightGold = Color(0xFFE4C47A);
  static const background = Color(0xFF101010);
  static const surface = Color(0xFF1B1B1B);
  static const field = Color(0xFF222222);
  static const border = Color(0xFF4A412E);
  static const foreground = Color(0xFFF3F0E8);

  static ThemeData dark() {
    final scheme = ColorScheme.fromSeed(
      seedColor: gold,
      brightness: Brightness.dark,
    ).copyWith(
      primary: gold,
      onPrimary: const Color(0xFF17130B),
      secondary: lightGold,
      onSecondary: const Color(0xFF201807),
      surface: surface,
      onSurface: foreground,
    );

    const rounded = BorderRadius.all(Radius.circular(12));
    const normalBorder = OutlineInputBorder(
      borderRadius: rounded,
      borderSide: BorderSide(color: border),
    );

    return ThemeData(
      useMaterial3: true,
      brightness: Brightness.dark,
      colorScheme: scheme,
      scaffoldBackgroundColor: background,
      canvasColor: surface,
      cardColor: surface,
      dividerColor: const Color(0xFF393226),
      iconTheme: const IconThemeData(color: lightGold),
      appBarTheme: const AppBarTheme(
        backgroundColor: Color(0xFF141414),
        foregroundColor: foreground,
        elevation: 0,
        surfaceTintColor: Colors.transparent,
      ),
      floatingActionButtonTheme: const FloatingActionButtonThemeData(
        backgroundColor: gold,
        foregroundColor: Color(0xFF17130B),
      ),
      navigationBarTheme: const NavigationBarThemeData(
        backgroundColor: Color(0xFF141414),
        indicatorColor: Color(0xFF3B2E13),
      ),
      inputDecorationTheme: const InputDecorationTheme(
        filled: true,
        fillColor: field,
        labelStyle: TextStyle(color: lightGold),
        hintStyle: TextStyle(color: Color(0xFFAAA397)),
        border: normalBorder,
        enabledBorder: normalBorder,
        focusedBorder: OutlineInputBorder(
          borderRadius: rounded,
          borderSide: BorderSide(color: gold, width: 1.6),
        ),
      ),
      snackBarTheme: const SnackBarThemeData(
        backgroundColor: Color(0xFF2B2B2B),
        contentTextStyle: TextStyle(color: foreground),
      ),
    );
  }
}
