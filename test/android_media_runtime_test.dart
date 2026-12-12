import 'package:flutter_test/flutter_test.dart';
import 'package:kazumi/services/player/media_runtime.dart';

void main() {
  test('no JNI on first attempt never enters the synchronous media wait', () {
    var ready = false;
    var checks = 0;
    var starts = 0;
    final runtime = AndroidMediaRuntime(
      hasJavaVm: () {
        checks++;
        return ready;
      },
      initialize: () => starts++,
    );
    expect(checks, 0);
    expect(runtime.ensureReady, throwsStateError);
    expect(starts, 0);
    ready = true;
    runtime.ensureReady();
    runtime.ensureReady();
    expect(checks, 2);
    expect(starts, 1);
  });

  test('a failed native load can be retried', () {
    var attempts = 0;
    final runtime = AndroidMediaRuntime(
      hasJavaVm: () => true,
      initialize: () {
        if (++attempts == 1) throw StateError('library unavailable');
      },
    );
    expect(runtime.ensureReady, throwsStateError);
    runtime.ensureReady();
    expect(attempts, 2);
  });
}
