import 'package:flutter/material.dart';

/// Colours of the driver screens. One colour always means one thing:
/// blue = go, yellow = cash, green = done, red = not done, purple = pickup from a supplier,
/// black = photo and office note, grey = nothing to do.
class DC {
  DC._();
  static const blue = Color(0xFF1D4ED8); // go: start, map, current stop (white text)
  static const yellow = Color(0xFFFFC400); // cash to take / cash collected (dark text)
  static const green = Color(0xFF047857); // done (white text)
  static const red = Color(0xFFC81E1E); // not done, nothing else is red
  static const purple = Color(0xFF6D28D9); // pickup from a supplier (white text)
  static const black = Color(0xFF0F172A); // photo, office note (white text)
  static const grey = Color(0xFFE2E8F0); // nothing to do
  static const bg = Color(0xFFEEF1F5);
  static const card = Colors.white;
  static const ink = Color(0xFF0F172A); // dark text
  static const mute = Color(0xFF475569); // secondary text
}
