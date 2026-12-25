// window_manager 0.7 keeps its earlier `windowManager` API as a deprecated
// bridge over nativeapi. The bridge is used here because it finds the Flutter
// window while it is still hidden on Windows, so the system title bar is
// removed before the first frame and never shows (ADR-0033). On Linux the
// runner removes the frame itself (ADR-0061) and the bridge only moves,
// resizes, minimizes, maximizes and closes the window: its title bar style
// and shadow calls must not be used there, they would add a second frame.
// ignore_for_file: deprecated_member_use

import 'dart:async';
import 'dart:io';
import 'dart:ui' show AppExitType;

import 'package:design_system/design_system.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:nativeapi/nativeapi.dart' as nativeapi show Point, Window, WindowManager;
import 'package:window_manager/legacy.dart';

import 'window_launch.dart';

/// The colors of the window buttons. They are the platforms' own, which
/// people know them by, so they are not part of the theme. White on
/// [closeHover] is 5.66:1.
abstract final class _ButtonColors {
  static const Color closeHover = Color(0xFFC42B1C);
  static const Color onClose = Colors.white;

  static const Color macClose = Color(0xFFFF5F57);
  static const Color macMinimize = Color(0xFFFEBC2E);
  static const Color macZoom = Color(0xFF28C840);

  /// All three while the window is in the background.
  static const Color macInactive = Color(0xFFD1D1D6);
  static const Color macEdge = Color(0x1F000000);
  static const Color macGlyph = Color(0x8C000000);
}

/// Where the app draws the window's buttons (ADR-0033).
enum WindowButtons {
  /// The operating system's frame is shown, or there is no window (tests, mobile).
  none,

  /// Minimize, maximize or restore, and close at the right (Windows, Linux).
  trailing,

  /// Close, minimize and zoom at the left (macOS).
  leading,
}

/// Who draws the window's title bar and its buttons (ADR-0061).
enum FramePolicy {
  /// The operating system or window manager: the app draws no window buttons
  /// and no drag or resize areas.
  system,

  /// The app, with the system title bar hidden.
  app,
}

/// The one rule that decides who draws the window frame, so there is never
/// more than one title bar or set of window buttons.
///
/// - **Linux: what the [runner] did.** It removes the frame before the window
///   exists (or leaves it, when the user chose the system's), and Dart cannot
///   ask the desktop who won. Without its word the system frame is assumed:
///   two title bars are worse than none of ours.
/// - **Windows and macOS: the app**, as ADR-0033 decided, unless
///   `HDS_SYSTEM_FRAME=1` asks for the system's.
/// - **Anything else** (Android, iOS, Fuchsia): there is no window frame.
FramePolicy framePolicy(String operatingSystem, Map<String, String> environment, {FramePolicy? runner}) => switch (operatingSystem) {
  'linux' => runner ?? FramePolicy.system,
  'windows' || 'macos' => environment['HDS_SYSTEM_FRAME'] == '1' ? FramePolicy.system : FramePolicy.app,
  _ => FramePolicy.system,
};

/// Counts the open dialogs: routes that darken the rest of the window. Menus
/// and drop-downs have no visible barrier and do not count.
class ModalDepthObserver extends NavigatorObserver {
  final ValueNotifier<int> _depth = ValueNotifier<int>(0);
  bool _disposed = false;

  ValueListenable<int> get depth => _depth;

  bool _isModal(Route<Object?>? route) => route is PopupRoute<Object?> && route.barrierColor != null;

  void _change(int by) {
    if (by == 0) {
      return;
    }
    // The navigator may report a route while it is being built, and the
    // listeners are above it: they are told once that is done.
    scheduleMicrotask(() {
      if (!_disposed) {
        _depth.value += by;
      }
    });
  }

  void dispose() {
    _disposed = true;
    _depth.dispose();
  }

  @override
  void didPush(Route<Object?> route, Route<Object?>? previousRoute) => _change(_isModal(route) ? 1 : 0);

  @override
  void didPop(Route<Object?> route, Route<Object?>? previousRoute) => _change(_isModal(route) ? -1 : 0);

  @override
  void didRemove(Route<Object?> route, Route<Object?>? previousRoute) => _change(_isModal(route) ? -1 : 0);

  @override
  void didReplace({Route<Object?>? newRoute, Route<Object?>? oldRoute}) =>
      _change((_isModal(newRoute) ? 1 : 0) - (_isModal(oldRoute) ? 1 : 0));
}

/// The app's window: which buttons it draws, its state, and what it is asked
/// to do. The system frame is hidden on Windows, macOS and Linux, so the app
/// draws the title bar and asks the window to move, resize, minimize,
/// maximize and close (ADR-0033, ADR-0061).
abstract class WindowFrame extends ChangeNotifier {
  WindowButtons get buttons;
  bool get maximized;
  bool get focused;
  bool get fullScreen;

  Future<void> minimize();
  Future<void> toggleMaximize();

  /// Asks the app to exit, as the system's close button would: unsaved work
  /// and running schedules are handled by the app's exit handler first.
  Future<void> close();

  /// Moves the window with the pointer that is down now.
  Future<void> startDragging();

  /// Opens the desktop's window menu at [position] in the window. Must be
  /// called while the button that asks for it is down. Does nothing where the
  /// desktop offers no such menu to apps.
  Future<void> showWindowMenu(Offset position) async {}

  /// Whether the user can choose between the app's frame and the system's
  /// (Linux).
  bool get canChooseFrame => false;

  /// Whether the next start uses the system's frame.
  bool get systemFrameNext => false;

  /// Whether `HDS_SYSTEM_FRAME` decides, whatever was chosen.
  bool get frameForcedByEnvironment => false;

  /// Chooses the frame of the next start. Throws if it cannot be saved; the
  /// choice is then unchanged.
  Future<void> setSystemFrameNext(bool value) async {}

  /// Writes a size that is still waiting to be saved (the app is closing).
  Future<void> flush() async {}

  /// Wraps everything the app shows, dialogs included: the window's buttons
  /// are painted above it, so they work while a dialog is open. While
  /// [modalDepth] is above zero the title bar's height moves the window too.
  ///
  /// [chromeOverride] is the brightness of the screen underneath when it does
  /// not follow the theme (the splash).
  ///
  /// The tree keeps one shape in every state: a changed parent above the app
  /// would rebuild the whole workbench and lose its state.
  Widget frame(Widget child, {ValueListenable<int>? modalDepth, Brightness? chromeOverride}) {
    if (buttons == WindowButtons.none) {
      return child;
    }
    return _FrameLayer(window: this, modalDepth: modalDepth, chromeOverride: chromeOverride, child: child);
  }

  /// Adds resize handles and a border where the system draws none.
  @protected
  Widget edges(Widget child, Color border) => child;
}

/// See [WindowFrame.frame].
class _FrameLayer extends StatelessWidget {
  const _FrameLayer({required this.window, required this.child, this.modalDepth, this.chromeOverride});

  final WindowFrame window;
  final Widget child;
  final ValueListenable<int>? modalDepth;
  final Brightness? chromeOverride;

  static final ThemeData _dark = buildHdsTheme(Brightness.dark);
  static final ThemeData _light = buildHdsTheme(Brightness.light);

  @override
  Widget build(BuildContext context) {
    final depth = modalDepth;
    final theme = switch (chromeOverride) {
      Brightness.dark => _dark,
      Brightness.light => _light,
      null => Theme.of(context),
    };
    final leading = window.buttons == WindowButtons.leading;
    return ListenableBuilder(
      listenable: Listenable.merge(<Listenable?>[window, depth]),
      child: child,
      builder: (BuildContext context, Widget? child) => window.edges(
        Stack(
          fit: StackFit.expand,
          children: <Widget>[
            child!,
            Positioned(
              top: 0,
              left: 0,
              right: 0,
              height: HdsSize.titleBarHeight,
              // Drags move the window; clicks go on to the dialog or its
              // barrier below.
              child: IgnorePointer(
                ignoring: (depth?.value ?? 0) <= 0,
                child: WindowDragArea(
                  key: const ValueKey<String>('modal-drag'),
                  window: window,
                  behavior: HitTestBehavior.translucent,
                  child: const SizedBox.expand(),
                ),
              ),
            ),
            Positioned(
              top: 0,
              left: leading ? 0 : null,
              right: leading ? null : 0,
              height: HdsSize.titleBarHeight - 1,
              child: Theme(
                data: theme,
                child: WindowControls(window: window, height: HdsSize.titleBarHeight - 1),
              ),
            ),
          ],
        ),
        theme.extension<HdsColors>()!.borderStrong,
      ),
    );
  }
}

/// Room for the window's buttons at one end of a title bar, so nothing is
/// drawn under them (they are painted by [WindowFrame.frame]). Zero wide when
/// the buttons are at the other end or the system draws them.
class WindowControlsSpace extends StatelessWidget {
  const WindowControlsSpace({super.key, required this.window, required this.leading});

  final WindowFrame window;

  /// True for the start of the bar, where macOS has its buttons.
  final bool leading;

  @override
  Widget build(BuildContext context) => switch (window.buttons) {
    WindowButtons.leading when leading => const SizedBox(width: _TrafficLights.width),
    WindowButtons.trailing when !leading => const SizedBox(width: _CaptionButton.width * 3),
    _ => const SizedBox.shrink(),
  };
}

/// No window to control: the system's frame, if any, stays.
class NoWindowFrame extends WindowFrame {
  @override
  WindowButtons get buttons => WindowButtons.none;
  @override
  bool get maximized => false;
  @override
  bool get focused => true;
  @override
  bool get fullScreen => false;
  @override
  Future<void> minimize() async {}
  @override
  Future<void> toggleMaximize() async {}
  @override
  Future<void> close() async {}
  @override
  Future<void> startDragging() async {}
}

/// The desktop window, through `window_manager`. On Windows and macOS the
/// system title bar and buttons are hidden here; on Linux the runner did that
/// already, or left the system's frame (see [framePolicy]).
class NativeWindowFrame extends WindowFrame with WindowListener {
  NativeWindowFrame._(this.buttons, {this.store, this.forced = false});

  @override
  final WindowButtons buttons;

  /// The runner's settings file (Linux).
  final WindowSettingsStore? store;

  /// Whether `HDS_SYSTEM_FRAME` decided the frame.
  final bool forced;

  /// Whether the plugin found the window. If not, the buttons still have to
  /// close the app: there may be no other way.
  bool _attached = false;
  bool _systemFrameNext = false;
  Timer? _saveLater;
  Future<void> _saving = Future<void>.value();
  bool _maximized = false;
  bool _focused = true;
  bool _fullScreen = false;

  @override
  bool get maximized => _maximized;
  @override
  bool get focused => _focused;
  @override
  bool get fullScreen => _fullScreen;

  @override
  bool get canChooseFrame => store != null;
  @override
  bool get systemFrameNext => _systemFrameNext;
  @override
  bool get frameForcedByEnvironment => forced;

  /// Takes over the window's title bar and buttons before the first frame.
  /// Returns a [NoWindowFrame], leaving the system frame and its buttons,
  /// where the [framePolicy] keeps it, there is no desktop window, or it
  /// cannot be changed.
  static Future<WindowFrame> start(WindowLaunch launch) async {
    if (kIsWeb) {
      return NoWindowFrame();
    }
    final policy = framePolicy(Platform.operatingSystem, Platform.environment, runner: launch.frame);
    if (Platform.isLinux) {
      return _startLinux(launch, policy);
    }
    if (policy == FramePolicy.system) {
      return NoWindowFrame();
    }
    final f = NativeWindowFrame._(Platform.isMacOS ? WindowButtons.leading : WindowButtons.trailing);
    try {
      await windowManager.ensureInitialized();
      if (await windowManager.getId() == 0) {
        // No window was found: keep the system's frame and buttons.
        return NoWindowFrame();
      }
      // Before the first frame: the runners show the window when Flutter
      // has drawn it, so the system title bar is gone before it is seen.
      await windowManager.setTitleBarStyle(TitleBarStyle.hidden, windowButtonVisibility: false);
      await windowManager.setMinimumSize(const Size(800, 560));
      await f._attach();
      return f;
    } on Object catch (e) {
      // The system frame stays; nothing else depends on this.
      debugPrint('The window frame could not be changed: ${e.runtimeType}');
      return NoWindowFrame();
    }
  }

  /// The runner has made the window: this only listens to it. Whatever fails,
  /// a window without a system frame keeps the app's buttons.
  static Future<WindowFrame> _startLinux(WindowLaunch launch, FramePolicy policy) async {
    final file = launch.file;
    if (policy == FramePolicy.system && file == null) {
      return NoWindowFrame();
    }
    final forced = Platform.environment['HDS_SYSTEM_FRAME'];
    final f = NativeWindowFrame._(
      policy == FramePolicy.app ? WindowButtons.trailing : WindowButtons.none,
      store: file == null ? null : WindowSettingsStore(file),
      forced: forced == '1' || forced == '0',
    );
    f._systemFrameNext = (await f.store?.load())?.systemFrame ?? false;
    try {
      await windowManager.ensureInitialized();
      if (await windowManager.getId() != 0) {
        await f._attach();
      }
    } on Object catch (e) {
      debugPrint('The window could not be found: ${e.runtimeType}');
    }
    return f;
  }

  Future<void> _attach() async {
    windowManager.addListener(this);
    _attached = true;
    _maximized = await windowManager.isMaximized();
    _fullScreen = await windowManager.isFullScreen();
  }

  void _set({bool? maximized, bool? focused, bool? fullScreen}) {
    final changed =
        (maximized != null && maximized != _maximized) ||
        (focused != null && focused != _focused) ||
        (fullScreen != null && fullScreen != _fullScreen);
    _maximized = maximized ?? _maximized;
    _focused = focused ?? _focused;
    _fullScreen = fullScreen ?? _fullScreen;
    if (changed) {
      notifyListeners();
    }
  }

  @override
  void onWindowMaximize() {
    _set(maximized: true);
    _rememberLater();
  }

  @override
  void onWindowUnmaximize() {
    _set(maximized: false);
    _rememberLater();
  }

  @override
  void onWindowResized() => _rememberLater();
  @override
  void onWindowFocus() => _set(focused: true);
  @override
  void onWindowBlur() => _set(focused: false);
  @override
  void onWindowEnterFullScreen() => _set(fullScreen: true);
  @override
  void onWindowLeaveFullScreen() => _set(fullScreen: false);

  /// Saves the size once the window has been left alone for a moment.
  void _rememberLater() {
    if (store == null) {
      return;
    }
    _saveLater?.cancel();
    _saveLater = Timer(const Duration(milliseconds: 500), () {
      _saveLater = null;
      unawaited(_save());
    });
  }

  Future<void> _save() => _saving = _guard('save', _remember);

  Future<void> _remember() async {
    final view = PlatformDispatcher.instance.implicitView;
    final maximized = _maximized;
    int? width;
    int? height;
    if (!maximized && !_fullScreen && view != null) {
      final size = view.physicalSize / view.devicePixelRatio;
      if (size.width >= WindowSettings.minWidth && size.height >= WindowSettings.minHeight) {
        width = size.width.round();
        height = size.height.round();
      }
    }
    await store?.update((WindowSettings s) => s.copyWith(width: width, height: height, maximized: maximized));
  }

  @override
  Future<void> flush() async {
    if (_saveLater != null) {
      _saveLater?.cancel();
      _saveLater = null;
      unawaited(_save());
    }
    // Also one that has already begun.
    await _saving;
  }

  @override
  Future<void> setSystemFrameNext(bool value) async {
    final s = store;
    if (s == null) {
      return;
    }
    try {
      await s.update((WindowSettings saved) => saved.copyWith(systemFrame: value));
      _systemFrameNext = value;
    } finally {
      notifyListeners();
    }
  }

  /// A window request that fails must not stop the app.
  Future<void> _guard(String what, Future<void> Function() action) async {
    try {
      await action();
    } on Object catch (e) {
      debugPrint('Window $what failed: ${e.runtimeType}');
    }
  }

  @override
  Future<void> minimize() => _guard('minimize', windowManager.minimize);

  @override
  Future<void> toggleMaximize() => _guard('maximize', () async {
    if (Platform.isLinux && await windowManager.isFullScreen()) {
      await windowManager.setFullScreen(false);
    } else if (await windowManager.isMaximized()) {
      await windowManager.unmaximize();
    } else {
      await windowManager.maximize();
    }
  });

  @override
  Future<void> close() => _guard('close', () async {
    // Asks the window to close, as the system's close button does (WM_CLOSE,
    // GTK delete-event, NSWindow close): the engine then asks the app's exit
    // handler, which stops schedules first. Calling exitApplication from
    // here instead made the Linux engine exit while a frame was being drawn,
    // so it is only the way out when the plugin has no window to close.
    if (_attached) {
      await windowManager.close();
    } else {
      await ServicesBinding.instance.exitApplication(AppExitType.cancelable);
    }
  });

  @override
  Future<void> startDragging() => _guard('move', windowManager.startDragging);

  @override
  Future<void> showWindowMenu(Offset position) => _guard('menu', () async {
    // Not `popUpWindowMenu`: it asks for the pointer's place on the screen,
    // which Wayland does not tell.
    if (Platform.isLinux && nativeapi.Window.isSystemMenuSupported()) {
      nativeapi.WindowManager.instance.getCurrent()?.showSystemMenu(nativeapi.Point(x: position.dx, y: position.dy));
    }
  });

  @override
  Widget edges(Widget child, Color border) {
    if (Platform.isWindows) {
      return VirtualWindowFrame(child: child);
    }
    if (!Platform.isLinux) {
      return child;
    }
    final filling = _maximized || _fullScreen;
    return DragToResizeArea(
      resizeEdgeSize: 6,
      enableResizeEdges: filling ? const <ResizeEdge>[] : null,
      child: DecoratedBox(
        position: DecorationPosition.foreground,
        decoration: filling ? const BoxDecoration() : BoxDecoration(border: Border.all(color: border)),
        child: child,
      ),
    );
  }

  @override
  void dispose() {
    _saveLater?.cancel();
    if (_attached) {
      windowManager.removeListener(this);
    }
    super.dispose();
  }
}

/// Moves the window when dragged, maximizes or restores it on a double click
/// and opens the desktop's window menu on a right click. Children that handle
/// the pointer themselves keep it.
class WindowDragArea extends StatelessWidget {
  const WindowDragArea({super.key, required this.window, required this.child, this.behavior = HitTestBehavior.opaque});

  final WindowFrame window;
  final Widget child;
  final HitTestBehavior behavior;

  @override
  Widget build(BuildContext context) {
    if (window.buttons == WindowButtons.none) {
      return child;
    }
    return Listener(
      behavior: behavior,
      // On the press, not the release: a Wayland desktop opens its menu only
      // while the button is down.
      onPointerDown: (PointerDownEvent e) {
        if (e.kind == PointerDeviceKind.mouse && e.buttons == kSecondaryButton) {
          unawaited(window.showWindowMenu(e.position));
        }
      },
      child: GestureDetector(
        key: const ValueKey<String>('window-drag'),
        behavior: behavior,
        onPanStart: (_) => unawaited(window.startDragging()),
        onDoubleTap: () => unawaited(window.toggleMaximize()),
        child: child,
      ),
    );
  }
}

/// The window's buttons, drawn by the app in the style of the platform. They
/// are above the navigator (see [WindowFrame.frame]), where there is no
/// overlay for tooltips; their names are read by assistive technology.
class WindowControls extends StatelessWidget {
  const WindowControls({super.key, required this.window, this.height = HdsSize.titleBarHeight});

  final WindowFrame window;
  final double height;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: window,
    builder: (BuildContext context, _) => switch (window.buttons) {
      WindowButtons.none => const SizedBox.shrink(),
      WindowButtons.trailing => Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          _CaptionButton(
            key: const ValueKey<String>('window-minimize'),
            label: 'Minimize',
            icon: _CaptionIcon.minimize,
            height: height,
            onPressed: window.minimize,
          ),
          _CaptionButton(
            key: const ValueKey<String>('window-maximize'),
            label: window.maximized ? 'Restore' : 'Maximize',
            icon: window.maximized ? _CaptionIcon.restore : _CaptionIcon.maximize,
            height: height,
            onPressed: window.toggleMaximize,
          ),
          _CaptionButton(
            key: const ValueKey<String>('window-close'),
            label: 'Close',
            icon: _CaptionIcon.close,
            height: height,
            danger: true,
            onPressed: window.close,
          ),
        ],
      ),
      WindowButtons.leading => _TrafficLights(window: window),
    },
  );
}

enum _CaptionIcon { minimize, maximize, restore, close }

/// A flat 46-pixel-wide caption button; close turns red on hover.
class _CaptionButton extends StatefulWidget {
  const _CaptionButton({
    super.key,
    required this.label,
    required this.icon,
    required this.height,
    required this.onPressed,
    this.danger = false,
  });

  final String label;
  final _CaptionIcon icon;
  final double height;
  final Future<void> Function() onPressed;
  final bool danger;

  static const double width = 46;

  @override
  State<_CaptionButton> createState() => _CaptionButtonState();
}

class _CaptionButtonState extends State<_CaptionButton> {
  bool _hover = false;
  bool _down = false;

  @override
  Widget build(BuildContext context) {
    final c = context.hds;
    final background = widget.danger && (_hover || _down)
        ? (_down ? _ButtonColors.closeHover.withValues(alpha: 0.85) : _ButtonColors.closeHover)
        : _down
        ? c.chromeHover.withValues(alpha: 0.9)
        : _hover
        ? c.chromeHover
        : Colors.transparent;
    final ink = widget.danger && (_hover || _down) ? _ButtonColors.onClose : c.chromeText;
    return Semantics(
      button: true,
      label: widget.label,
      child: MouseRegion(
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() {
          _hover = false;
          _down = false;
        }),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapDown: (_) => setState(() => _down = true),
          onTapCancel: () => setState(() => _down = false),
          onTap: () {
            setState(() => _down = false);
            unawaited(widget.onPressed());
          },
          child: AnimatedContainer(
            duration: HdsMotion.of(context, HdsMotion.fast),
            width: _CaptionButton.width,
            height: widget.height,
            color: background,
            alignment: Alignment.center,
            child: CustomPaint(size: const Size(10, 10), painter: _CaptionIconPainter(widget.icon, ink)),
          ),
        ),
      ),
    );
  }
}

/// Thin line glyphs, crisp at any scale (no icon font).
class _CaptionIconPainter extends CustomPainter {
  _CaptionIconPainter(this.icon, this.color);

  final _CaptionIcon icon;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final p = Paint()
      ..color = color
      ..strokeWidth = 1
      ..style = PaintingStyle.stroke
      ..isAntiAlias = true;
    final w = size.width;
    final h = size.height;
    switch (icon) {
      case _CaptionIcon.minimize:
        canvas.drawLine(Offset(0, h / 2), Offset(w, h / 2), p);
      case _CaptionIcon.maximize:
        canvas.drawRect(Rect.fromLTWH(0.5, 0.5, w - 1, h - 1), p);
      case _CaptionIcon.restore:
        canvas.drawRect(Rect.fromLTWH(0.5, 2.5, w - 3, h - 3), p);
        canvas.drawPath(
          Path()
            ..moveTo(2.5, 2.5)
            ..lineTo(2.5, 0.5)
            ..lineTo(w - 0.5, 0.5)
            ..lineTo(w - 0.5, h - 2.5)
            ..lineTo(w - 2.5, h - 2.5),
          p,
        );
      case _CaptionIcon.close:
        canvas.drawLine(Offset.zero, Offset(w, h), p);
        canvas.drawLine(Offset(w, 0), Offset(0, h), p);
    }
  }

  @override
  bool shouldRepaint(_CaptionIconPainter old) => old.icon != icon || old.color != color;
}

/// macOS-style buttons drawn by the app: close, minimize and zoom, grey when
/// the window is in the background, with their symbols on hover.
class _TrafficLights extends StatefulWidget {
  const _TrafficLights({required this.window});

  final WindowFrame window;

  static const double _light = 12;
  static const double _gap = 8;
  static const double _glyph = 8;
  static const double width = 3 * _light + 2 * _gap + 2 * HdsSpace.md;

  @override
  State<_TrafficLights> createState() => _TrafficLightsState();
}

class _TrafficLightsState extends State<_TrafficLights> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final w = widget.window;
    final active = w.focused || _hover;
    Widget light(String key, String label, Color color, IconData glyph, Future<void> Function() onTap) => Semantics(
      button: true,
      label: label,
      child: GestureDetector(
        key: ValueKey<String>(key),
        behavior: HitTestBehavior.opaque,
        onTap: () => unawaited(onTap()),
        child: Container(
          width: _TrafficLights._light,
          height: _TrafficLights._light,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: active ? color : _ButtonColors.macInactive,
            border: Border.all(color: _ButtonColors.macEdge, width: 0.5),
          ),
          alignment: Alignment.center,
          child: _hover ? Icon(glyph, size: _TrafficLights._glyph, color: _ButtonColors.macGlyph) : null,
        ),
      ),
    );
    return MouseRegion(
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: HdsSpace.md),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            light('window-close', 'Close', _ButtonColors.macClose, Icons.close, w.close),
            const SizedBox(width: _TrafficLights._gap),
            light('window-minimize', 'Minimize', _ButtonColors.macMinimize, Icons.remove, w.minimize),
            const SizedBox(width: _TrafficLights._gap),
            light(
              'window-maximize',
              w.maximized ? 'Restore' : 'Zoom',
              _ButtonColors.macZoom,
              w.maximized ? Icons.close_fullscreen : Icons.open_in_full,
              w.toggleMaximize,
            ),
          ],
        ),
      ),
    );
  }
}

/// A plain title bar for screens shown before the workbench (start-up and
/// its failure): the product's name, a drag area and room for the window's
/// buttons.
class PlainTitleBar extends StatelessWidget {
  const PlainTitleBar({super.key, required this.window, required this.title});

  final WindowFrame window;
  final String title;

  @override
  Widget build(BuildContext context) {
    if (window.buttons == WindowButtons.none) {
      return const SizedBox.shrink();
    }
    final c = context.hds;
    return SizedBox(
      key: const ValueKey<String>('plain-title-bar'),
      height: HdsSize.titleBarHeight,
      child: Stack(
        children: <Widget>[
          Positioned.fill(
            child: WindowDragArea(
              window: window,
              child: ColoredBox(color: c.chrome),
            ),
          ),
          Positioned.fill(
            child: Row(
              children: <Widget>[
                WindowControlsSpace(window: window, leading: true),
                const SizedBox(width: HdsSpace.md),
                IgnorePointer(
                  child: Text(
                    title,
                    style: HdsFonts.sansStyle(size: HdsType.body, weight: FontWeight.w600, color: c.chromeText),
                  ),
                ),
                const Spacer(),
                WindowControlsSpace(window: window, leading: false),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
