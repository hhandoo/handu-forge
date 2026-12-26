import 'package:flutter/foundation.dart';

import '../app/app_controller.dart';
import '../engine/engine.dart';

/// State of the Python workspace: the Pythons and environments of this
/// computer, the packages in them and the operation that changes one.
class PythonController extends ChangeNotifier {
  PythonController(this.engine, this.app);

  final Engine engine;
  final AppController app;
}
