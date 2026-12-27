import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:design_system/design_system.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:handu_forge/src/app/app.dart';
import 'package:handu_forge/src/app/scope.dart';
import 'package:handu_forge/src/engine/engine.dart';
import 'package:handu_forge/src/shell/brand.dart';
import 'package:handu_forge/src/shell/shell.dart';
import 'package:handu_forge/src/shell/window_frame.dart';
import 'package:material_ui/material_ui.dart';

import 'fake_engine.dart';

/// A window that records what the app asked of it.
class FakeWindowFrame extends WindowFrame {
  FakeWindowFrame(this.buttons);

  @override
  final WindowButtons buttons;
  final List<String> calls = <String>[];
  bool _maximized = false;
  bool _focused = true;

  @override
  bool get maximized => _maximized;
  @override
  bool get focused => _focused;
  @override
  bool get fullScreen => false;

  set focused(bool value) {
    _focused = value;
    notifyListeners();
  }

  @override
  Future<void> minimize() async => calls.add('minimize');

  @override
  Future<void> toggleMaximize() async {
    calls.add('toggleMaximize');
    _maximized = !_maximized;
    notifyListeners();
  }

  @override
  Future<void> close() async => calls.add('close');

  @override
  Future<void> startDragging() async => calls.add('startDragging');

  @override
  Future<void> showWindowMenu(Offset position) async => calls.add('menu ${position.dx.round()},${position.dy.round()}');

  @override
  Future<void> flush() async => calls.add('flush');

  @override
  Widget edges(Widget child, Color border) => KeyedSubtree(key: const ValueKey<String>('fake-frame'), child: child);
}

/// An engine whose start-up fails, to show the start-up failure screen.
class _FailingEngine extends FakeEngine {
  @override
  Future<EngineStatus> init({String? dataDirOverride}) async => throw StateError('the data folder is read-only');
}

Future<void> pumpWithWindow(WidgetTester tester, WindowFrame window, {FakeEngine? engine, Size size = const Size(1600, 1000)}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(HanduForgeApp(engine: engine ?? FakeEngine(), checkUpdatesOnLaunch: false, window: window));
  await tester.pumpAndSettle();
}

const ValueKey<String> _minimize = ValueKey<String>('window-minimize');
const ValueKey<String> _maximize = ValueKey<String>('window-maximize');
const ValueKey<String> _close = ValueKey<String>('window-close');
final Finder _leadingSpace = find.byWidgetPredicate((Widget w) => w is WindowControlsSpace && w.leading);
final Finder _trailingSpace = find.byWidgetPredicate((Widget w) => w is WindowControlsSpace && !w.leading);

void main() {
  testWidgets('without a window frame the title bar draws no window buttons', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1600, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(HanduForgeApp(engine: FakeEngine(), checkUpdatesOnLaunch: false));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey<String>('title-bar')), findsOneWidget);
    expect(find.byKey(_close), findsNothing);
    expect(find.byKey(const ValueKey<String>('window-drag')), findsNothing);
  });

  testWidgets('the app draws minimize, maximize and close at the right of its title bar', (WidgetTester tester) async {
    final window = FakeWindowFrame(WindowButtons.trailing);
    await pumpWithWindow(tester, window);
    // The frame wraps the whole app (resize edges and border).
    expect(find.byKey(const ValueKey<String>('fake-frame')), findsOneWidget);

    final bar = tester.getRect(find.byKey(const ValueKey<String>('title-bar')));
    final close = tester.getRect(find.byKey(_close));
    final maximize = tester.getRect(find.byKey(_maximize));
    final minimize = tester.getRect(find.byKey(_minimize));
    // In order at the right edge, inside the title bar.
    expect(close.right, bar.right);
    expect(maximize.right, lessThanOrEqualTo(close.left));
    expect(minimize.right, lessThanOrEqualTo(maximize.left));
    expect(close.top, greaterThanOrEqualTo(bar.top));
    expect(close.bottom, lessThanOrEqualTo(bar.bottom));
    // The bar keeps exactly their room free.
    final space = tester.getRect(find.descendant(of: find.byKey(const ValueKey<String>('title-bar')), matching: _trailingSpace));
    expect(space.left, minimize.left);
    expect(space.right, close.right);
    // The network chip is still there, left of the buttons.
    expect(tester.getRect(find.text('Local-first')).right, lessThan(minimize.left));

    await tester.tap(find.byKey(_minimize));
    await tester.pump();
    expect(window.calls, <String>['minimize']);

    expect(find.bySemanticsLabel('Maximize'), findsOneWidget);
    await tester.tap(find.byKey(_maximize));
    await tester.pumpAndSettle();
    expect(window.calls.last, 'toggleMaximize');
    // Maximized: the button now restores.
    expect(find.bySemanticsLabel('Restore'), findsOneWidget);
    expect(find.bySemanticsLabel('Maximize'), findsNothing);
    await tester.tap(find.byKey(_maximize));
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel('Maximize'), findsOneWidget);

    await tester.tap(find.byKey(_close));
    await tester.pump();
    expect(window.calls.last, 'close');
  });

  testWidgets('the empty title bar moves the window and a double click maximizes it', (WidgetTester tester) async {
    final window = FakeWindowFrame(WindowButtons.trailing);
    await pumpWithWindow(tester, window);
    final bar = tester.getRect(find.byKey(const ValueKey<String>('title-bar')));
    final project = tester.getRect(find.byKey(const ValueKey<String>('title-project')));
    final search = tester.getRect(find.byKey(const ValueKey<String>('command-search')));
    final network = tester.getRect(find.byKey(const ValueKey<String>('title-network')));
    // Room is kept on both sides of the search box to move the window by.
    expect(search.left - project.right, greaterThanOrEqualTo(32));
    expect(network.left - search.right, greaterThanOrEqualTo(32));
    // Empty space between the project menu and the command search box.
    final empty = Offset((project.right + search.left) / 2, bar.center.dy);

    await tester.dragFrom(empty, const Offset(120, 40));
    await tester.pumpAndSettle();
    expect(window.calls, <String>['startDragging']);

    window.calls.clear();
    await tester.tapAt(empty);
    await tester.pump(kDoubleTapMinTime);
    await tester.tapAt(empty);
    await tester.pumpAndSettle();
    expect(window.calls, <String>['toggleMaximize']);
    expect(window.maximized, isTrue);

    // The product mark is part of the drag area too.
    window.calls.clear();
    await tester.dragFrom(tester.getCenter(find.byKey(const ValueKey<String>('product-mark'))), const Offset(80, 0));
    await tester.pumpAndSettle();
    expect(window.calls, <String>['startDragging']);
  });

  testWidgets('controls in the title bar keep their own clicks', (WidgetTester tester) async {
    final window = FakeWindowFrame(WindowButtons.trailing);
    await pumpWithWindow(tester, window);
    // The command search opens the palette and does not move the window.
    await tester.tap(find.text('Search or run a command'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey<String>('command-palette')), findsOneWidget);
    expect(window.calls, isEmpty);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();

    // A menu opens on click; it does not maximize on a double click.
    await tester.tap(find.byKey(const ValueKey<String>('app-menu')));
    await tester.pumpAndSettle();
    expect(find.text('File'), findsOneWidget);
    expect(window.calls, isEmpty);
  });

  for (final width in <double>[800, 899, 900, 1000, 1100, 1280, 1600]) {
    testWidgets('nothing in the title bar overlaps at ${width.toInt()} px, with a long project name', (WidgetTester tester) async {
      final window = FakeWindowFrame(WindowButtons.trailing);
      // Not on Home, whose own header is another matter.
      await pumpWithWindow(tester, window, engine: FakeEngine()..layout = '{"workspace": "connections"}', size: Size(width, 700));
      final scope = AppScope.of(tester.element(find.byType(Shell)));
      await scope.app.createProject('/home/projects', 'A project with a name that is much too long for any title bar');
      await tester.pump();
      expect(tester.takeException(), isNull);
      Rect at(String key) => tester.getRect(find.byKey(ValueKey<String>(key)));
      final parts = <Rect>[
        for (final k in <String>[
          'product-mark',
          'app-menu',
          'title-project',
          'command-search',
          'title-network',
          'title-messages',
          'window-minimize',
        ])
          at(k),
      ];
      for (var i = 1; i < parts.length; i++) {
        expect(parts[i].left, greaterThanOrEqualTo(parts[i - 1].right), reason: 'part $i');
      }
      expect(parts.last.right, lessThan(width));
      final search = at('command-search');
      expect(search.left - at('title-project').right, greaterThanOrEqualTo(32), reason: 'room to move the window by');
      // Below 900 px it is an icon.
      if (width < 900) {
        expect(search.width, HdsSize.iconButton);
      }
      // Let the toast go.
      await tester.pump(const Duration(seconds: 5));
    });
  }

  testWidgets('the search box is centered in the window and the project menu lines up with the page', (WidgetTester tester) async {
    await pumpWithWindow(tester, FakeWindowFrame(WindowButtons.trailing));
    final search = tester.getRect(find.byKey(const ValueKey<String>('command-search')));
    expect(search.center.dx, 800);
    expect(search.width, 420);
    final project = tester.getRect(find.byKey(const ValueKey<String>('title-project')));
    expect(project.left, greaterThanOrEqualTo(HdsSize.navWidthExpanded));
  });

  testWidgets('macOS-style buttons sit at the left, before the product name', (WidgetTester tester) async {
    final window = FakeWindowFrame(WindowButtons.leading);
    await pumpWithWindow(tester, window);
    final close = tester.getRect(find.byKey(_close));
    final minimize = tester.getRect(find.byKey(_minimize));
    final zoom = tester.getRect(find.byKey(_maximize));
    final product = tester.getRect(find.byKey(const ValueKey<String>('product-mark')));
    expect(close.right, lessThan(minimize.left));
    expect(minimize.right, lessThan(zoom.left));
    expect(zoom.right, lessThan(product.left));
    final space = tester.getRect(find.descendant(of: find.byKey(const ValueKey<String>('title-bar')), matching: _leadingSpace));
    expect(space.right, greaterThan(zoom.right));
    expect(space.width, tester.getSize(find.byType(WindowControls)).width);
    expect(close.width, 12);

    await tester.tap(find.byKey(_close));
    await tester.tap(find.byKey(_minimize));
    await tester.tap(find.byKey(_maximize));
    await tester.pumpAndSettle();
    expect(window.calls, <String>['close', 'minimize', 'toggleMaximize']);
    expect(find.bySemanticsLabel('Restore'), findsOneWidget);

    // A window in the background shows grey buttons.
    Color fill() =>
        ((tester.widget<Container>(find.descendant(of: find.byKey(_close), matching: find.byType(Container))).decoration! as BoxDecoration)
            .color)!;
    final active = fill();
    window.focused = false;
    await tester.pump();
    expect(fill(), isNot(active));
  });

  testWidgets('a narrow window keeps a title bar with the window buttons', (WidgetTester tester) async {
    final window = FakeWindowFrame(WindowButtons.trailing);
    await pumpWithWindow(tester, window, size: const Size(640, 900));
    expect(find.byKey(const ValueKey<String>('title-bar')), findsNothing);
    expect(find.byKey(const ValueKey<String>('plain-title-bar')), findsOneWidget);
    await tester.tap(find.byKey(_close));
    await tester.pump();
    expect(window.calls, <String>['close']);
  });

  testWidgets('the start-up failure screen can still be moved and closed', (WidgetTester tester) async {
    final window = FakeWindowFrame(WindowButtons.trailing);
    await pumpWithWindow(tester, window, engine: _FailingEngine());
    expect(find.text('handuFORGE could not start'), findsOneWidget);
    expect(find.byType(Shell), findsNothing);
    expect(find.byKey(const ValueKey<String>('plain-title-bar')), findsOneWidget);
    await tester.dragFrom(
      tester.getTopLeft(find.byKey(const ValueKey<String>('plain-title-bar'))) + const Offset(300, 20),
      const Offset(60, 0),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(_close));
    await tester.pump();
    expect(window.calls, <String>['startDragging', 'close']);
  });

  testWidgets('the window can be moved and minimized from the splash while the engine starts', (WidgetTester tester) async {
    final window = FakeWindowFrame(WindowButtons.trailing);
    final engine = _SlowEngine()..progress = const StartupProgressDto(stage: 'metadata', elapsedMs: 0);
    tester.view.physicalSize = const Size(1600, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(HanduForgeApp(engine: engine, checkUpdatesOnLaunch: false, window: window));
    await tester.pump();
    // The splash: logo, name and version at once, a moving line and what is
    // going on only when starting takes long.
    expect(find.byKey(const ValueKey<String>('splash')), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('splash-logo')), findsOneWidget);
    expect(find.descendant(of: find.byKey(const ValueKey<String>('splash')), matching: find.text(productName)), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('splash-bar')), findsNothing);
    await tester.pump(const Duration(milliseconds: 1300));
    expect(find.byKey(const ValueKey<String>('splash-bar')), findsOneWidget);
    expect(find.text('Opening your data…'), findsOneWidget);
    expect(find.text('v${engine.appInfo().version}'), findsOneWidget);
    // No bar is drawn on it, but the top moves the window and the buttons work.
    await tester.tap(find.byKey(_minimize));
    expect(window.calls, <String>['minimize']);
    await tester.dragFrom(const Offset(400, 12), const Offset(80, 40));
    expect(window.calls, <String>['minimize', 'startDragging']);
    engine.started.complete();
    await tester.pumpAndSettle();
    expect(find.byType(Shell), findsOneWidget);
    // The splash has faded out; the title bar shows the logo, name and version.
    expect(find.byKey(const ValueKey<String>('splash')), findsNothing);
    final mark = find.byKey(const ValueKey<String>('product-mark'));
    expect(find.descendant(of: mark, matching: find.byType(BrandLogo)), findsOneWidget);
    expect(find.descendant(of: mark, matching: find.bySemanticsLabel('handuFORGE')), findsOneWidget);
    expect(find.descendant(of: mark, matching: find.text('v${engine.appInfo().version}')), findsOneWidget);
    expect(tester.getTopLeft(mark).dx, lessThan(40), reason: 'the brand sits at the top left');
  });

  testWidgets('NoWindowFrame draws nothing and ignores requests', (WidgetTester tester) async {
    final window = NoWindowFrame();
    addTearDown(window.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Material(
          child: Column(
            children: <Widget>[
              PlainTitleBar(window: window, title: 'x'),
              WindowControls(window: window),
            ],
          ),
        ),
      ),
    );
    expect(find.byKey(const ValueKey<String>('plain-title-bar')), findsNothing);
    expect(find.byKey(_close), findsNothing);
    await window.close();
    await window.toggleMaximize();
    expect(window.maximized, isFalse);
  });

  testWidgets('the plain title bar centers its title in its height', (WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: buildHdsTheme(Brightness.light),
        home: Align(
          alignment: Alignment.topLeft,
          child: PlainTitleBar(window: FakeWindowFrame(WindowButtons.trailing), title: 'handuFORGE'),
        ),
      ),
    );
    final bar = tester.getRect(find.byKey(const ValueKey<String>('plain-title-bar')));
    expect(tester.getCenter(find.text('handuFORGE')).dy, closeTo(bar.center.dy, 1));
  });

  testWidgets('the window buttons and the title bar work while a dialog is open', (WidgetTester tester) async {
    final window = FakeWindowFrame(WindowButtons.trailing);
    await pumpWithWindow(tester, window);
    unawaited(
      showDialog<void>(
        context: tester.element(find.byType(Shell)),
        builder: (BuildContext context) => const AlertDialog(title: Text('A question')),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('A question'), findsOneWidget);

    await tester.tap(find.byKey(_minimize));
    await tester.tap(find.byKey(_maximize));
    await tester.tap(find.byKey(_close));
    await tester.pumpAndSettle();
    expect(window.calls, <String>['minimize', 'toggleMaximize', 'close']);
    expect(find.text('A question'), findsOneWidget);

    // Dragging the title bar moves the window and leaves the dialog open,
    // also where a menu or the search box is below the barrier.
    window.calls.clear();
    final search = tester.getCenter(find.byKey(const ValueKey<String>('command-search')));
    await tester.dragFrom(search, const Offset(80, 30));
    await tester.pumpAndSettle();
    expect(window.calls, <String>['startDragging']);
    expect(find.text('A question'), findsOneWidget);

    // A click there still closes the dialog, as anywhere beside it.
    window.calls.clear();
    await tester.tapAt(search);
    await tester.pump(kDoubleTapTimeout);
    await tester.pumpAndSettle();
    expect(find.text('A question'), findsNothing);
    expect(find.byKey(const ValueKey<String>('command-palette')), findsNothing);
    expect(window.calls, isEmpty);

    // Closed: the search box has its clicks and drags back.
    await tester.dragFrom(search, const Offset(80, 30));
    await tester.pumpAndSettle();
    expect(window.calls, isEmpty);
    await tester.tapAt(search);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey<String>('command-palette')), findsOneWidget);
  });

  testWidgets('controls of a dialog under the title bar strip keep their clicks', (WidgetTester tester) async {
    final window = FakeWindowFrame(WindowButtons.trailing);
    await pumpWithWindow(tester, window);
    var pressed = 0;
    unawaited(
      showDialog<void>(
        context: tester.element(find.byType(Shell)),
        builder: (BuildContext context) => Align(
          alignment: Alignment.topCenter,
          child: TextButton(onPressed: () => pressed++, child: const Text('At the top')),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.getCenter(find.text('At the top')).dy, lessThan(HdsSize.titleBarHeight));
    await tester.tap(find.text('At the top'));
    await tester.pump(kDoubleTapTimeout);
    await tester.pumpAndSettle();
    expect(pressed, 1);
    expect(window.calls, isEmpty);
  });

  testWidgets('a menu is not a dialog: a click on the title bar only closes it', (WidgetTester tester) async {
    final modals = ModalDepthObserver();
    addTearDown(modals.dispose);
    await tester.pumpWidget(
      MaterialApp(
        navigatorObservers: <NavigatorObserver>[modals],
        home: Scaffold(
          body: PopupMenuButton<int>(itemBuilder: (_) => const <PopupMenuEntry<int>>[PopupMenuItem<int>(value: 1, child: Text('One'))]),
        ),
      ),
    );
    await tester.tap(find.byType(PopupMenuButton<int>));
    await tester.pumpAndSettle();
    expect(find.text('One'), findsOneWidget);
    expect(modals.depth.value, 0);
    final navigator = tester.state<NavigatorState>(find.byType(Navigator))..pop();
    unawaited(showDialog<void>(context: navigator.context, builder: (_) => const SizedBox.shrink()));
    unawaited(showDialog<void>(context: navigator.context, builder: (_) => const SizedBox.shrink()));
    await tester.pumpAndSettle();
    expect(modals.depth.value, 2);
    navigator.pop();
    await tester.pumpAndSettle();
    expect(modals.depth.value, 1);
    navigator.popUntil((Route<Object?> r) => r.isFirst);
    await tester.pumpAndSettle();
    expect(modals.depth.value, 0);
  });

  testWidgets('a right press on the title bar opens the window menu at the pointer', (WidgetTester tester) async {
    final window = FakeWindowFrame(WindowButtons.trailing);
    await pumpWithWindow(tester, window);
    final mark = tester.getCenter(find.byKey(const ValueKey<String>('product-mark')));
    final gesture = await tester.startGesture(mark, kind: PointerDeviceKind.mouse, buttons: kSecondaryButton);
    // While the button is still down: Wayland refuses the menu later.
    expect(window.calls, <String>['menu ${mark.dx.round()},${mark.dy.round()}']);
    await gesture.up();
    await tester.pumpAndSettle();
    expect(window.calls, hasLength(1));

    // Not on the bar's own controls.
    window.calls.clear();
    await tester.tapAt(
      tester.getCenter(find.byKey(const ValueKey<String>('command-search'))),
      buttons: kSecondaryButton,
      kind: PointerDeviceKind.mouse,
    );
    await tester.pumpAndSettle();
    expect(window.calls, isEmpty);
  });

  testWidgets('maximizing keeps the state of the workbench', (WidgetTester tester) async {
    final window = FakeWindowFrame(WindowButtons.trailing);
    await pumpWithWindow(tester, window);
    final before = tester.state(find.byType(Shell));
    await window.toggleMaximize();
    await tester.pumpAndSettle();
    expect(tester.state(find.byType(Shell)), same(before));
    await window.toggleMaximize();
    await tester.pumpAndSettle();
    expect(tester.state(find.byType(Shell)), same(before));
  });

  testWidgets('closing the app saves a size that is still waiting', (WidgetTester tester) async {
    final window = FakeWindowFrame(WindowButtons.trailing);
    await pumpWithWindow(tester, window);
    window.calls.clear();
    await tester.runAsync(() async {
      final answer = ServicesBinding.instance.handleRequestAppExit();
      for (var i = 0; i < 20; i++) {
        await tester.pump(const Duration(milliseconds: 20));
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect((await answer).name, 'exit');
    });
    expect(window.calls, <String>['flush']);
  });

  group('framePolicy (ADR-0061)', () {
    test('Linux does what the runner did, and never guesses', () {
      const env = <String, String>{};
      expect(framePolicy('linux', env, runner: FramePolicy.app), FramePolicy.app);
      expect(framePolicy('linux', env, runner: FramePolicy.system), FramePolicy.system);
      // The runner has read HDS_SYSTEM_FRAME already; a second reading here
      // could disagree and bring back two title bars.
      expect(framePolicy('linux', const <String, String>{'HDS_SYSTEM_FRAME': '1'}, runner: FramePolicy.app), FramePolicy.app);
      // No word from the runner: the desktop's frame may be there.
      expect(framePolicy('linux', env), FramePolicy.system);
      expect(framePolicy('linux', const <String, String>{'HDS_SYSTEM_FRAME': '0'}), FramePolicy.system);
    });

    test('Windows and macOS use the app frame unless HDS_SYSTEM_FRAME=1', () {
      for (final os in <String>['windows', 'macos']) {
        expect(framePolicy(os, const <String, String>{}), FramePolicy.app, reason: os);
        expect(framePolicy(os, const <String, String>{'HDS_SYSTEM_FRAME': '1'}), FramePolicy.system, reason: os);
        expect(framePolicy(os, const <String, String>{}, runner: FramePolicy.system), FramePolicy.app, reason: os);
      }
    });

    test('mobile and other systems have no window frame to draw', () {
      for (final os in <String>['android', 'ios', 'fuchsia']) {
        expect(framePolicy(os, const <String, String>{}), FramePolicy.system, reason: os);
      }
    });
  });

  testWidgets('with the system frame the workbench draws no window buttons and no drag area', (WidgetTester tester) async {
    final engine = FakeEngine();
    final window = NoWindowFrame();
    addTearDown(window.dispose);
    await tester.binding.setSurfaceSize(const Size(1400, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(HanduForgeApp(engine: engine, checkUpdatesOnLaunch: false, window: window));
    await tester.pumpAndSettle();
    for (final key in <String>['window-minimize', 'window-maximize', 'window-close', 'window-drag']) {
      expect(find.byKey(ValueKey<String>(key)), findsNothing, reason: key);
    }
    // The app's own bar stays: it is a toolbar, not a title bar.
    expect(find.byKey(const ValueKey<String>('product-mark')), findsOneWidget);
  });
}

/// An engine that starts only when the test says so.
class _SlowEngine extends FakeEngine {
  final Completer<void> started = Completer<void>();

  @override
  Future<EngineStatus> init({String? dataDirOverride}) async {
    await started.future;
    return super.init(dataDirOverride: dataDirOverride);
  }
}
