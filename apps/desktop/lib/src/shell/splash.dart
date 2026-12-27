import 'dart:async';

import 'package:design_system/design_system.dart';
import 'package:material_ui/material_ui.dart';

import 'brand.dart';

/// The logo drawn on the splash. The Linux runner draws the same file
/// (`linux/runner/native_splash.cc`).
const String splashLogoAsset = 'assets/brand/handuforge-512.png';

/// How large the splash draws the logo in a window of [windowHeight]. The
/// Linux runner uses the same numbers, so its logo and this one cover each
/// other; `test/startup_test.dart` compares the two.
double splashLogoSize(double windowHeight) => (windowHeight * 0.45).clamp(120.0, 340.0);

/// The start-up screen: the logo exactly in the middle, the product's name
/// below it and the version at the bottom, on the same dark ground in both
/// themes. Only when starting takes longer than [slowAfter] a moving line and
/// [status] say what is going on. Nothing here waits for show, and nothing
/// fades in: the first picture is the whole one.
class SplashView extends StatelessWidget {
  const SplashView({super.key, this.status = '', this.version, this.child});

  /// What start-up is doing now; empty when there is nothing to say.
  final String status;

  /// The running version; null until it is known.
  final String? version;

  /// Shown below the name in place of the line and [status], for start-up
  /// work that needs its own panel.
  final Widget? child;

  static const Duration slowAfter = Duration(milliseconds: 1200);

  static const HdsColors _colors = HdsColors.dark;
  static final ThemeData _theme = buildHdsTheme(Brightness.dark);
  static const double _nameSize = 22;

  /// Decodes the logo, so that it is in the first frame. Never throws, and
  /// gives up after 200 ms: a missing or slow logo must not hold the app up.
  static Future<void> precacheLogo() async {
    final done = Completer<void>();
    void finish() {
      if (!done.isCompleted) {
        done.complete();
      }
    }

    final stream = const AssetImage(splashLogoAsset).resolve(ImageConfiguration.empty);
    final listener = ImageStreamListener((_, _) => finish(), onError: (_, _) => finish());
    stream.addListener(listener);
    await done.future.timeout(const Duration(milliseconds: 200), onTimeout: () {});
    stream.removeListener(listener);
  }

  @override
  Widget build(BuildContext context) {
    final panel = child;
    return Theme(
      data: _theme,
      child: SizedBox.expand(
        child: ColoredBox(
          key: const ValueKey<String>('splash'),
          color: _colors.splash,
          child: LayoutBuilder(
            builder: (BuildContext context, BoxConstraints box) =>
                panel == null ? _centred(splashLogoSize(box.maxHeight)) : _withPanel(panel, box.maxHeight),
          ),
        ),
      ),
    );
  }

  Widget _logo(double size) => Image.asset(
    splashLogoAsset,
    key: const ValueKey<String>('splash-logo'),
    width: size,
    height: size,
    filterQuality: FilterQuality.medium,
    gaplessPlayback: true,
    excludeFromSemantics: true,
    errorBuilder: (BuildContext context, Object error, StackTrace? stack) => SizedBox.square(dimension: size),
  );

  static final Widget _name = Text(
    productName,
    style: HdsFonts.sansStyle(size: _nameSize, weight: FontWeight.w600, color: _colors.text),
  );

  Widget? get _versionLine => version == null || version!.isEmpty
      ? null
      : Text(
          'v$version',
          style: HdsFonts.sansStyle(size: HdsType.caption, color: _colors.textMuted),
        );

  /// The logo's place depends on the window alone: the rest hangs below it.
  Widget _centred(double logo) => Stack(
    alignment: Alignment.center,
    children: <Widget>[
      _logo(logo),
      Positioned.fill(
        child: Column(
          children: <Widget>[
            const Spacer(),
            SizedBox(height: logo),
            Expanded(
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: HdsSpace.xl),
                // Large text in a small window scales down instead of leaving it.
                child: FittedBox(
                  alignment: Alignment.topCenter,
                  fit: BoxFit.scaleDown,
                  child: Padding(
                    padding: const EdgeInsets.only(top: HdsSpace.xl),
                    child: Column(
                      children: <Widget>[
                        _name,
                        const SizedBox(height: HdsSpace.xl),
                        _Slow(status: status),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
      if (_versionLine case final Widget line) Positioned(bottom: HdsSpace.xl, child: line),
    ],
  );

  /// The logo gives way to the panel in a small window.
  Widget _withPanel(Widget panel, double height) => Center(
    child: SingleChildScrollView(
      primary: false,
      padding: const EdgeInsets.fromLTRB(HdsSpace.xl, HdsSize.titleBarHeight, HdsSpace.xl, HdsSpace.xl),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          _logo((height * 0.115).clamp(56.0, 120.0)),
          const SizedBox(height: HdsSpace.md),
          _name,
          const SizedBox(height: HdsSpace.xl),
          // Text around it has the color of the app's own theme.
          DefaultTextStyle.merge(style: _theme.textTheme.bodyMedium, child: panel),
          if (_versionLine case final Widget line) ...<Widget>[const SizedBox(height: HdsSpace.xl), line],
        ],
      ),
    ),
  );
}

/// The moving line and the status, once start-up has taken a moment. Their
/// room is kept from the start.
class _Slow extends StatefulWidget {
  const _Slow({required this.status});

  final String status;

  @override
  State<_Slow> createState() => _SlowState();
}

class _SlowState extends State<_Slow> {
  Timer? _timer;
  bool _shown = false;

  static const double _barWidth = 200;
  static const double _height = 40;

  /// The seconds in "(12 s)" are not read out each time they change.
  static final RegExp _seconds = RegExp(r' \(\d+ s\)$');

  @override
  void initState() {
    super.initState();
    _timer = Timer(SplashView.slowAfter, () => setState(() => _shown = true));
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!_shown) {
      return const SizedBox(height: _height);
    }
    return Semantics(
      liveRegion: true,
      label: '$productName is starting. ${widget.status.replaceFirst(_seconds, '')}'.trimRight(),
      child: ExcludeSemantics(
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: _height),
          child: Column(
            children: <Widget>[
              SizedBox(
                width: _barWidth,
                child: HdsActivityBar(
                  key: const ValueKey<String>('splash-bar'),
                  color: SplashView._colors.accentFill,
                  semanticsLabel: null,
                ),
              ),
              const SizedBox(height: HdsSpace.lg),
              Text(
                widget.status,
                key: const ValueKey<String>('splash-status'),
                style: HdsFonts.sansStyle(size: HdsType.caption, color: SplashView._colors.textMuted),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
