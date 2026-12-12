import 'dart:ffi';
import 'dart:io';

import 'package:media_kit/media_kit.dart';

/// Both playback and source health create players, including offline playback
/// that never creates a WebView. Keep the check next to player creation.
Player createMediaPlayer({required PlayerConfiguration configuration}) {
  if (Platform.isAndroid) _androidRuntime.ensureReady();
  return Player(configuration: configuration);
}

final _androidRuntime = AndroidMediaRuntime(
  hasJavaVm: () {
    // Same ABI as the pinned media_kit AndroidHelper. Its synchronous polling
    // loop cannot be interrupted by a Dart timeout if the plugin never
    // supplied the Java VM to the helper.
    final getVm = DynamicLibrary.open('libmediakitandroidhelper.so')
        .lookupFunction<Pointer<Void> Function(), Pointer<Void> Function()>(
            'MediaKitAndroidHelperGetJavaVM');
    return getVm() != nullptr;
  },
  initialize: MediaKit.ensureInitialized,
);

class AndroidMediaRuntime {
  AndroidMediaRuntime({required this.hasJavaVm, required this.initialize});

  final bool Function() hasJavaVm;
  final void Function() initialize;
  bool _ready = false;

  void ensureReady() {
    if (_ready) return;
    if (!hasJavaVm()) {
      throw StateError('Android media helper has no Java VM');
    }
    initialize();
    _ready = true;
  }
}
