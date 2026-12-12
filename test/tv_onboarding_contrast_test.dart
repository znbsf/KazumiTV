import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:kazumi/bean/widget/tv_visuals.dart';
import 'package:kazumi/pages/my/my_controller.dart';
import 'package:kazumi/pages/onboarding/onboarding_page.dart';
import 'package:kazumi/plugins/plugins_controller.dart';
import 'package:kazumi/services/platform/tv_mode.dart';
import 'package:kazumi/services/storage/storage.dart';

class _My extends Fake implements MyController {}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  setUpAll(() async {
    TvMode.setEnabledForTesting(true);
    dir = await Directory.systemTemp.createTemp('kazumi_tv_contrast_');
    Hive.init(dir.path);
    await GStorage.init();
  });
  tearDownAll(() async {
    TvMode.setEnabledForTesting(false);
    await Hive.close();
    await dir.delete(recursive: true);
  });
  for (final brightness in Brightness.values) {
    testWidgets(
        'onboarding exit keeps matching foreground on focus $brightness',
        (tester) async {
      final theme = TvVisuals.theme(
          ThemeData(colorSchemeSeed: Colors.green, brightness: brightness));
      await tester.pumpWidget(MaterialApp(
          theme: theme,
          home: OnboardingPage(
            pluginsController: PluginsController(),
            myController: _My(),
          )));
      await tester.pump(const Duration(milliseconds: 400));
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      final label = find.text('退出');
      final context = tester.element(label);
      expect(Focus.of(context).hasPrimaryFocus, isTrue);
      expect(DefaultTextStyle.of(context).style.color,
          theme.colorScheme.onPrimary);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      expect(
          Focus.of(tester.element(find.text('同意并继续'))).hasPrimaryFocus, isTrue);
    });
  }
}
