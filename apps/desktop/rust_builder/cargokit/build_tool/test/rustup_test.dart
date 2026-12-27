// Run with: dart run test/rustup_test.dart
import 'package:build_tool/src/rustup.dart';
import 'package:build_tool/src/util.dart';
import 'package:test/test.dart';

void main() {
  tearDown(() => testRunCommandOverride = null);

  // handuFORGE pins its toolchain by number (CARGOKIT_TOOLCHAIN). One that is
  // not recognised is installed again, over the network, at each build.
  test('a toolchain named by its version counts as installed', () {
    testRunCommandOverride = (args) => TestRunCommandResult(
          stdout: switch (args.arguments.join(' ')) {
            'toolchain list' => 'stable-x86_64-unknown-linux-gnu\n'
                '1.100.1-x86_64-unknown-linux-gnu (active, default)\n'
                'my-own-build\n',
            _ => 'x86_64-unknown-linux-gnu\n',
          },
        );
    final rustup = Rustup();
    expect(rustup.installedTargets('1.100.1'), ['x86_64-unknown-linux-gnu']);
    expect(rustup.installedTargets('stable'), ['x86_64-unknown-linux-gnu']);
    expect(rustup.installedTargets('1.89'), isNull);
    expect(rustup.installedTargets('my-own-build'), isNull);
  });
}
