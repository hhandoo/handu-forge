/// SQL editing support: a dialect-aware tokenizer, statement ranges, the
/// data-change check, a layout-only formatter, catalog-driven completion, function signature
/// help and a
/// [CodeController] that renders syntax highlighting.
library;

import 'package:code_editor/code_editor.dart' show CodeController;

export 'src/classify.dart';
export 'src/completion.dart';
export 'src/formatter.dart';
export 'src/highlighting_controller.dart';
export 'src/signature.dart';
export 'src/statements.dart';
export 'src/tokenizer.dart';
