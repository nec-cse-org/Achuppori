import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../config/help_topics.dart';
import '../config/theme.dart';
import '../models/developer_profile.dart';
import '../widgets/app_scaffold.dart';
import '../widgets/developer_showcase.dart';
import '../widgets/developer_team.dart';

class HelpScreen extends StatefulWidget {
  const HelpScreen({super.key, this.aboutPage = kIsWeb});

  /// Only the website shows the moving badges. The constant default also lets
  /// the compiler drop them from the Android and iOS builds.
  final bool aboutPage;

  @override
  State<HelpScreen> createState() => _HelpScreenState();
}

class _HelpScreenState extends State<HelpScreen>
    with SingleTickerProviderStateMixin {
  final _search = TextEditingController();
  final _scroll = ScrollController();
  final _aboutRow = GlobalKey();
  late final _about = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 750),
    reverseDuration: const Duration(milliseconds: 500),
  );
  late final _unfold = CurvedAnimation(
    parent: _about,
    curve: Curves.easeInOutCubic,
    reverseCurve: Curves.easeInOutCubic,
  );
  bool _aboutOpen = false;
  bool _prepared = false;
  bool _preparing = false;

  /// Scroll range followed while the section unfolds; null when not following.
  ({double from, double to})? _follow;
  double _lastOffset = 0;

  bool get _showsAbout => widget.aboutPage && !usesPhoneLayout(context);

  @override
  void initState() {
    super.initState();
    _about.addListener(_followUnfolding);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_showsAbout && !_prepared) {
      _prepared = true;
      _prepareAbout();
    }
  }

  /// Draws the section once, hidden behind the page. The first drawing takes
  /// the browser about half a second and would freeze the unfolding.
  Future<void> _prepareAbout() async {
    await Future.wait([
      for (final developer in achupporiDevelopers)
        precacheImage(
          AssetImage(developer.imageAsset),
          context,
          onError: (_, _) {},
        ),
      // The page's own entrance comes first.
      Future<void>.delayed(const Duration(milliseconds: 500)),
    ]);
    if (!mounted || _aboutOpen) return;
    setState(() => _preparing = true);
    await WidgetsBinding.instance.endOfFrame;
    if (mounted) setState(() => _preparing = false);
  }

  @override
  void dispose() {
    _unfold.dispose();
    _about.dispose();
    _scroll.dispose();
    _search.dispose();
    super.dispose();
  }

  void _show(String query) => _search.value = TextEditingValue(
    text: query,
    selection: TextSelection.collapsed(offset: query.length),
  );

  void _toggleAbout() {
    setState(() => _aboutOpen = !_aboutOpen);
    _follow = null;
    if (_aboutOpen) {
      final row = _aboutRow.currentContext!.findRenderObject()! as RenderBox;
      final page = _scroll.position.context.storageContext.findRenderObject()!;
      final top = row.localToGlobal(Offset.zero, ancestor: page).dy;
      _lastOffset = _scroll.offset;
      _follow = (from: _lastOffset, to: _lastOffset + top - 16);
    }
    if (MediaQuery.disableAnimationsOf(context)) {
      _about.value = _aboutOpen ? 1 : 0;
    } else if (_aboutOpen) {
      _about.forward();
    } else {
      _about.reverse();
    }
  }

  /// Glides the page along, leaving the row at the top and the team below it.
  void _followUnfolding() {
    if (_follow == null) return;
    // The page has its new height only after layout.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final follow = _follow;
      if (!mounted || follow == null || !_scroll.hasClients) return;
      // Someone scrolling by hand takes over.
      if ((_scroll.offset - _lastOffset).abs() > 1) {
        _follow = null;
        return;
      }
      final position = _scroll.position;
      final wanted = follow.from + (follow.to - follow.from) * _unfold.value;
      _lastOffset = wanted.clamp(
        position.minScrollExtent,
        position.maxScrollExtent,
      );
      _scroll.jumpTo(_lastOffset);
      if (_about.isCompleted) _follow = null;
    });
  }

  @override
  Widget build(BuildContext context) => Stack(
    fit: StackFit.expand,
    children: [
      if (_preparing)
        ExcludeFocus(
          child: ExcludeSemantics(
            child: OverflowBox(
              alignment: Alignment.topCenter,
              maxHeight: double.infinity,
              child: Opacity(
                opacity: 0.99,
                child: DeveloperShowcase(
                  viewportHeight: MediaQuery.sizeOf(context).height,
                ),
              ),
            ),
          ),
        ),
      _page(context),
    ],
  );

  Widget _page(BuildContext context) => AppScaffold(
    appBar: AppBar(title: const Text('Help')),
    body: LayoutBuilder(
      builder: (context, page) => SingleChildScrollView(
        controller: _scroll,
        padding: const EdgeInsets.symmetric(vertical: 40),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Center(
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 960),
                  child: ListenableBuilder(
                    listenable: _search,
                    builder: (context, _) => _questions(context),
                  ),
                ),
              ),
            ),
            if (_showsAbout)
              _Unfolding(
                animation: _unfold,
                child: DeveloperShowcase(viewportHeight: page.maxHeight),
              ),
          ],
        ),
      ),
    ),
  );

  Widget _questions(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Semantics(
        header: true,
        child: Text(
          'How can we help?',
          textAlign: TextAlign.center,
          style: Theme.of(context).textTheme.headlineLarge,
        ),
      ),
      const SizedBox(height: 24),
      Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 560),
          child: _SearchBox(controller: _search),
        ),
      ),
      const SizedBox(height: 16),
      _CommonQuestions(onSelected: _show),
      const SizedBox(height: 40),
      ..._results(context),
      _Contact(
        about: _showsAbout
            ? _AboutRow(
                key: _aboutRow,
                open: _aboutOpen,
                animation: _unfold,
                onTap: _toggleAbout,
              )
            : null,
      ),
      if (!_showsAbout) ...[const SizedBox(height: 32), const DeveloperTeam()],
    ],
  );

  List<Widget> _results(BuildContext context) {
    final query = _search.text.trim();
    if (query.isEmpty) {
      return [
        for (final section in helpSections)
          _Section(title: section.title, topics: section.topics),
      ];
    }
    final found = [
      for (final section in helpSections)
        ...section.topics.where((topic) => topic.matches(query)),
    ];
    return [
      Semantics(
        liveRegion: true,
        child: _Section(
          title: switch (found.length) {
            0 => 'No results',
            1 => '1 result',
            final count => '$count results',
          },
          topics: found,
        ),
      ),
    ];
  }
}

class _SearchBox extends StatelessWidget {
  const _SearchBox({required this.controller});

  final TextEditingController controller;

  @override
  Widget build(BuildContext context) {
    OutlineInputBorder border(Color color, [double width = 1]) =>
        OutlineInputBorder(
          borderRadius: BorderRadius.circular(14),
          borderSide: BorderSide(color: color, width: width),
        );
    return DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(14),
        boxShadow: [
          BoxShadow(
            color: AppTheme.primary.withValues(alpha: 0.08),
            blurRadius: 20,
            offset: const Offset(0, 6),
          ),
        ],
      ),
      child: TextField(
        controller: controller,
        textInputAction: TextInputAction.search,
        decoration: InputDecoration(
          hintText: 'Search help',
          filled: true,
          fillColor: AppTheme.surfaceWhite,
          contentPadding: const EdgeInsets.symmetric(vertical: 18),
          prefixIcon: const Icon(Icons.search_rounded),
          suffixIcon: controller.text.isEmpty
              ? null
              : IconButton(
                  tooltip: 'Clear search',
                  icon: const Icon(Icons.close_rounded),
                  onPressed: controller.clear,
                ),
          border: border(AppTheme.primaryBorder),
          enabledBorder: border(AppTheme.primaryBorder),
          focusedBorder: border(AppTheme.primary, 1.5),
        ),
      ),
    );
  }
}

class _CommonQuestions extends StatelessWidget {
  const _CommonQuestions({required this.onSelected});

  final ValueChanged<String> onSelected;

  @override
  Widget build(BuildContext context) => Wrap(
    alignment: WrapAlignment.center,
    crossAxisAlignment: WrapCrossAlignment.center,
    spacing: 8,
    runSpacing: 8,
    children: [
      const Text(
        'Common questions:',
        style: TextStyle(fontSize: 13, color: AppTheme.textSecondary),
      ),
      for (final topic in commonHelpTopics)
        OutlinedButton(
          onPressed: () => onSelected(topic.question),
          style: OutlinedButton.styleFrom(
            backgroundColor: AppTheme.surfaceWhite,
            foregroundColor: AppTheme.textPrimary,
            side: const BorderSide(color: AppTheme.primaryBorder),
            shape: const StadiumBorder(),
            minimumSize: const Size(0, 44),
            padding: const EdgeInsets.symmetric(horizontal: 16),
            textStyle: const TextStyle(
              fontFamily: AppTheme.userFont,
              fontSize: 13,
              fontWeight: FontWeight.w500,
            ),
          ),
          child: Text(topic.question, textAlign: TextAlign.center),
        ),
    ],
  );
}

class _Section extends StatelessWidget {
  const _Section({required this.title, required this.topics});

  final String title;
  final List<HelpTopic> topics;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(bottom: 32),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Semantics(
          header: true,
          child: Text(title, style: Theme.of(context).textTheme.titleLarge),
        ),
        if (topics.isNotEmpty) ...[
          const SizedBox(height: 12),
          Card(
            margin: EdgeInsets.zero,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 20),
              child: LayoutBuilder(
                builder: (context, constraints) =>
                    _rows(constraints.maxWidth >= 640 ? 2 : 1),
              ),
            ),
          ),
        ],
      ],
    ),
  );

  Widget _rows(int columns) => Column(
    children: [
      for (var i = 0; i < topics.length; i += columns) ...[
        if (i > 0) const Divider(height: 1, color: AppTheme.border),
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            for (var column = 0; column < columns; column++) ...[
              if (column > 0) const SizedBox(width: 32),
              Expanded(
                child: i + column < topics.length
                    ? _Topic(number: i + column + 1, topic: topics[i + column])
                    : const SizedBox.shrink(),
              ),
            ],
          ],
        ),
      ],
    ],
  );
}

class _Topic extends StatelessWidget {
  const _Topic({required this.number, required this.topic});

  final int number;
  final HelpTopic topic;

  @override
  Widget build(BuildContext context) => MergeSemantics(
    child: Padding(
      padding: const EdgeInsets.symmetric(vertical: 18),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.baseline,
        textBaseline: TextBaseline.alphabetic,
        children: [
          ExcludeSemantics(
            child: Text(
              '$number'.padLeft(2, '0'),
              // Equal digit widths keep the questions lined up.
              style: const TextStyle(
                fontSize: 12,
                color: AppTheme.textMuted,
                fontFeatures: [FontFeature.tabularFigures()],
              ),
            ),
          ),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  topic.question,
                  style: const TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                    color: AppTheme.textPrimary,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  topic.answer,
                  style: const TextStyle(
                    fontSize: 14,
                    height: 1.45,
                    color: AppTheme.textSecondary,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    ),
  );
}

class _Contact extends StatelessWidget {
  const _Contact({required this.about});

  final Widget? about;

  @override
  Widget build(BuildContext context) => Card(
    margin: EdgeInsets.zero,
    child: Column(
      children: [
        const ListTile(
          leading: Icon(Icons.support_agent_rounded),
          title: Text('Need assistance?'),
          subtitle: Text('Contact the print station staff.'),
        ),
        if (about case final about?) ...[
          const Divider(height: 1, color: AppTheme.border),
          about,
        ],
      ],
    ),
  );
}

class _AboutRow extends StatelessWidget {
  const _AboutRow({
    super.key,
    required this.open,
    required this.animation,
    required this.onTap,
  });

  final bool open;
  final Animation<double> animation;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    // The subtitle gives way to the same words in the section's heading.
    final subtitle = ReverseAnimation(animation);
    return Semantics(
      expanded: open,
      child: ListTile(
        leading: const Icon(Icons.info_outline_rounded),
        // Inside the title, so the name stays centred once the subtitle folds.
        minTileHeight: 72,
        title: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('About Achuppori'),
            SizeTransition(
              sizeFactor: subtitle,
              child: FadeTransition(
                opacity: subtitle,
                child: Text(
                  'Meet the developers',
                  style: Theme.of(context).textTheme.bodyMedium,
                ),
              ),
            ),
          ],
        ),
        trailing: RotationTransition(
          turns: Tween(begin: 0.0, end: 0.5).animate(animation),
          child: const Icon(Icons.expand_more_rounded),
        ),
        onTap: onTap,
      ),
    );
  }
}

/// Unfolds [child] downwards while it fades in, rises and settles into size.
class _Unfolding extends StatelessWidget {
  const _Unfolding({required this.animation, required this.child});

  final Animation<double> animation;
  final Widget child;

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: animation,
    child: FadeTransition(
      opacity: animation.drive(
        CurveTween(curve: const Interval(0.2, 1, curve: Curves.easeOut)),
      ),
      child: RepaintBoundary(
        child: Padding(padding: const EdgeInsets.only(top: 32), child: child),
      ),
    ),
    builder: (context, child) {
      final value = animation.value;
      if (value == 0) return const SizedBox.shrink();
      return ClipRect(
        // Badges may swing past the edge once the section is open.
        clipBehavior: value < 1 ? Clip.hardEdge : Clip.none,
        child: Align(
          alignment: Alignment.topCenter,
          heightFactor: value,
          child: Transform.translate(
            offset: Offset(0, 28 * (1 - value)),
            child: Transform.scale(
              scale: 0.97 + 0.03 * value,
              alignment: Alignment.topCenter,
              child: child,
            ),
          ),
        ),
      );
    },
  );
}
