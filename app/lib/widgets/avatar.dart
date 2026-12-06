import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../theme/privio_colors.dart';

/// A circular avatar with the contact's initials, or their picture.
///
/// Profile photos are end-to-end encrypted like everything else, so until one
/// has been fetched and decrypted this is what the list shows.
class PrivioAvatar extends StatelessWidget {
  const PrivioAvatar({
    required this.label,
    super.key,
    this.size = 44,
    this.seed = 0,
    this.isGroup = false,
    this.imageBytes,
  });

  final String label;
  final double size;
  final int seed;
  final bool isGroup;

  /// The decrypted profile picture. Null until this device has both the pointer
  /// and the owner's profile key, which is the normal state for a stranger.
  final Uint8List? imageBytes;

  /// The colours a person or a group is drawn in until a picture arrives.
  ///
  /// A pair each, lighter at the top left and deeper at the bottom right, so a
  /// row of them reads as a row of people rather than as a row of the same
  /// grey circle. Which pair is decided on this device from an id it already
  /// holds; nothing is stored and nobody is told.
  ///
  /// Every pair is measured in `avatar_test.dart`: white initials reach 4.5:1
  /// where they are drawn, in the middle, and never fall under 3:1 anywhere.
  static const List<(Color, Color)> gradients = [
    (Color(0xFF3D74F0), Color(0xFF2748B8)), // blue
    (Color(0xFF8B5CF6), Color(0xFF5B2FC4)), // violet
    (Color(0xFFD6409F), Color(0xFF9B1F6E)), // magenta
    (Color(0xFFE5484D), Color(0xFFA8232B)), // rose
    (Color(0xFFC77A0A), Color(0xFF8F4E06)), // amber
    (Color(0xFF1E9E57), Color(0xFF0F6B3A)), // green
    (Color(0xFF0E9AA0), Color(0xFF0A6470)), // teal
    (Color(0xFF5B6CF0), Color(0xFF3440B0)), // indigo
  ];

  /// The pair [seed] is drawn in. The same seed is the same pair, always.
  static (Color, Color) gradientFor(int seed) => gradients[seed.abs() % gradients.length];

  String get _initials {
    final parts = label.trim().split(RegExp(r'\s+'));
    if (parts.isEmpty || parts.first.isEmpty) return '?';
    final first = parts.first.substring(0, 1).toUpperCase();
    if (parts.length == 1) return first;
    return first + parts.last.substring(0, 1).toUpperCase();
  }

  @override
  Widget build(BuildContext context) {
    final (light, deep) = gradientFor(seed);
    return SizedBox(
      width: size,
      height: size,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          Container(
            width: size,
            height: size,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              gradient: LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [light, deep],
              ),
            ),
            // A hair of light around the edge, on top of the colour or the
            // picture: what lifts a circle off a black list.
            foregroundDecoration: BoxDecoration(
              shape: BoxShape.circle,
              border: Border.all(color: const Color(0x1FFFFFFF)),
            ),
            clipBehavior: Clip.antiAlias,
            alignment: Alignment.center,
            child: switch (this) {
              _ when imageBytes != null => Image.memory(
                  imageBytes!,
                  width: size,
                  height: size,
                  fit: BoxFit.cover,
                  // A picture that will not decode falls back to initials
                  // rather than a broken box.
                  errorBuilder: (_, __, ___) => _Initials(text: _initials, size: size),
                ),
              _ when isGroup =>
                Icon(Icons.group_rounded, size: size * 0.5, color: PrivioColors.textPrimary),
              _ => _Initials(text: _initials, size: size),
            },
          ),
        ],
      ),
    );
  }
}

class _Initials extends StatelessWidget {
  const _Initials({required this.text, required this.size});

  final String text;
  final double size;

  @override
  Widget build(BuildContext context) => Text(
        text,
        style: TextStyle(
          fontSize: size * 0.36,
          fontWeight: FontWeight.w700,
          letterSpacing: 0.2,
          color: PrivioColors.textPrimary,
        ),
      );
}
