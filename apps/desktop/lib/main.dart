import 'dart:io';

import 'package:design_system/design_system.dart';
import 'package:material_ui/material_ui.dart';

import 'src/app/app.dart';
import 'src/app/startup_trace.dart';
import 'src/engine/engine.dart';
import 'src/settings/components.dart' show componentsReport, printComponentsFlag;
import 'src/shell/splash.dart';
import 'src/shell/window_frame.dart';
import 'src/shell/window_launch.dart';

/// Nothing here may wait for the engine: until [runApp] the window is empty,
/// and a failure before it would leave a process nobody sees. The engine is
/// loaded under the splash, which can also say what went wrong.
Future<void> main(List<String> args) async {
  final launch = WindowLaunch.parse(args);
  final trace = StartupTrace(processStart: launch.startMicros);
  WidgetsFlutterBinding.ensureInitialized();
  const engine = BridgeEngine();

  // `handu_forge --print-components`: print the versions About > Components
  // shows and exit, opening no window and no data folder (release smoke test).
  if (args.contains(printComponentsFlag)) {
    await engine.load();
    stdout.write(await componentsReport(engine));
    await stdout.flush();
    exit(0);
  }

  HdsFonts.registerLicenses();
  // The app draws its own title bar and window buttons (ADR-0033, ADR-0061).
  // The logo is decoded meanwhile, so that the first frame is the whole splash.
  final logo = SplashView.precacheLogo();
  final window = await NativeWindowFrame.start(launch);
  trace.mark('window_ready');
  await logo;
  trace.mark('run_app');
  runApp(HanduForgeApp(engine: engine, window: window, trace: trace));
}
