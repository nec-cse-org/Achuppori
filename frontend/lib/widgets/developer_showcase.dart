import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

import '../config/theme.dart';
import '../models/developer_profile.dart';
import 'developer_carousel.dart';

/// Heading and moving badges of the team, opened inside Help on the website.
class DeveloperShowcase extends StatefulWidget {
  const DeveloperShowcase({super.key, required this.viewportHeight});

  /// Visible page height, used to size the badges.
  final double viewportHeight;

  @override
  State<DeveloperShowcase> createState() => _DeveloperShowcaseState();
}

class _DeveloperShowcaseState extends State<DeveloperShowcase> {
  /// Heading, spacing and the Help row that stays above the badges.
  static const _otherContent = 300.0;

  final _focus = FocusNode(skipTraversal: true);
  int? _open;

  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  void _flip(int index) {
    // Escape works only while something in here has focus.
    if (!_focus.hasFocus) _focus.requestFocus();
    setState(() => _open = _open == index ? null : index);
  }

  Future<void> _openLink(String url) async {
    try {
      if (await launchUrl(Uri.parse(url), mode: LaunchMode.platformDefault)) {
        return;
      }
    } catch (_) {
      // Missing browser or mail handlers must not break navigation.
    }
    if (mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('Unable to open link.')));
    }
  }

  @override
  Widget build(BuildContext context) => CallbackShortcuts(
    bindings: {
      const SingleActivator(LogicalKeyboardKey.escape): () =>
          setState(() => _open = null),
    },
    child: Focus(
      focusNode: _focus,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _Heading(onOpenLink: _openLink),
          const SizedBox(height: 16),
          DeveloperCarousel(
            developers: achupporiDevelopers,
            initialIndex: achupporiDevelopers.indexWhere(
              (developer) => developer.name == 'Hari Muthu Ganesh',
            ),
            open: _open,
            scale:
                ((widget.viewportHeight - _otherContent) /
                        DeveloperCarousel.stageHeight)
                    .clamp(0.88, 1.25),
            onFlip: _flip,
            onOpenLink: _openLink,
          ),
        ],
      ),
    ),
  );
}

class _Heading extends StatelessWidget {
  const _Heading({required this.onOpenLink});

  final ValueChanged<String> onOpenLink;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 24),
    child: Column(
      children: [
        const Text(
          'ACHUPPORI · TEN PEOPLE',
          textAlign: TextAlign.center,
          style: TextStyle(
            fontSize: 12,
            letterSpacing: 3,
            fontWeight: FontWeight.w600,
            color: AppTheme.textSecondary,
          ),
        ),
        const SizedBox(height: 6),
        Semantics(
          header: true,
          child: Text(
            'Meet the developers',
            textAlign: TextAlign.center,
            style: Theme.of(context).textTheme.headlineLarge,
          ),
        ),
        const SizedBox(height: 4),
        TextButton.icon(
          onPressed: () => onOpenLink('https://achuppori.vercel.app/'),
          icon: const Icon(Icons.north_east_rounded, size: 16),
          label: const Text('Achuppori website'),
        ),
      ],
    ),
  );
}
