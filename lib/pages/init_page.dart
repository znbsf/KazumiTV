import 'dart:async';
import 'dart:io';
import 'package:flutter/services.dart' show SystemNavigator;
import 'package:kazumi/services/platform/tv_mode.dart';
import 'package:kazumi/bean/widget/tv_visuals.dart';
import 'package:flutter/material.dart';
import 'package:kazumi/bean/dialog/dialog_helper.dart';
import 'package:kazumi/pages/my/my_controller.dart';
import 'package:kazumi/services/sync/bangumi_sync_service.dart';
import 'package:kazumi/services/sync/danmaku_shield_sync_service.dart';
import 'package:kazumi/services/sync/webdav.dart';
import 'package:kazumi/services/storage/storage.dart';
import 'package:kazumi/plugins/plugins_controller.dart';
import 'package:flutter_modular/flutter_modular.dart';
import 'package:kazumi/pages/collect/collect_controller.dart';
import 'package:kazumi/services/logging/logger.dart';
import 'package:kazumi/services/shaders/shader_asset_service.dart';
import 'package:kazumi/pages/download/download_controller.dart';
import 'package:kazumi/pages/plugin_editor/plugin_update_actions.dart';
import 'package:kazumi/services/download/background_download_service.dart';
import 'package:kazumi/services/platform/windows_shortcut.dart';
import 'package:kazumi/services/platform/platform_environment_service.dart';
import 'package:kazumi/services/update/startup_update_check.dart';
import 'package:kazumi/services/update/startup_rule_update_check.dart';
import 'package:kazumi/navigation.dart';

class InitPage extends StatefulWidget {
  const InitPage({
    super.key,
    required this.pluginsController,
    required this.collectController,
    required this.shaderAssetService,
    required this.myController,
    required this.downloadController,
    required this.danmakuShieldSync,
  });

  final PluginsController pluginsController;
  final CollectController collectController;
  final ShaderAssetService shaderAssetService;
  final MyController myController;
  final DownloadController downloadController;
  final DanmakuShieldSyncService danmakuShieldSync;

  @override
  State<InitPage> createState() => _InitPageState();
}

class _InitPageState extends State<InitPage> {
  PluginsController get pluginsController => widget.pluginsController;
  CollectController get collectController => widget.collectController;
  ShaderAssetService get shaderAssetService => widget.shaderAssetService;
  MyController get myController => widget.myController;
  DownloadController get downloadController => widget.downloadController;

  @override
  void initState() {
    super.initState();
    unawaited(_initializeApp());
  }

  final _clock = Stopwatch()..start();
  bool _rulesFailed = false;
  bool _waitingForDownloads = false;
  late final Future<void> _downloadsReady;

  Future<void> _initializeApp() async {
    widget.danmakuShieldSync.start();
    _migrateStorage();
    _loadShaders();
    unawaited(myController.loadShieldList());
    _webDavInit();
    _bangumiInit();
    _downloadsReady = _initializeDownloads();

    await _checkRunningOnX11();
    await _showShortcutDialog();
    await _openLibrary();
  }

  Future<void> _openLibrary() async {
    if (!mounted) return;
    if (_rulesFailed) setState(() => _rulesFailed = false);
    try {
      await pluginsController.init();
    } catch (error, stackTrace) {
      KazumiLogger().e('Plugin: failed to initialize rules',
          error: error, stackTrace: stackTrace);
      // A read failure is not a first launch. Never overwrite existing rules.
      if (mounted) setState(() => _rulesFailed = true);
      return;
    }
    if (!mounted) return;
    KazumiLogger().i('Startup: rules ready ${_clock.elapsedMilliseconds}ms');
    setState(() => _waitingForDownloads = true);
    // Keep the direct download route and old-data migration ready before navigation.
    await _downloadsReady;
    KazumiLogger().i('Startup: library ready ${_clock.elapsedMilliseconds}ms');

    if (!mounted) {
      return;
    }
    if (TvMode.enabled) debugPrint('KazumiStartup ready');
    // First launch: no installed rules yet, hand over to the onboarding flow.
    // OnboardingPage takes care of navigating to the default page and
    // triggering the auto update check afterwards.
    if (pluginsController.pluginList.isEmpty) {
      context.navigate('/onboarding');
      return;
    }

    if (!mounted) {
      return;
    }
    final updateController = myController;
    unawaited(runStartupUpdateCheck(
      isEnabled: () => GStorage.getSetting(SettingsKeys.autoUpdate),
      checkForUpdate: () async {
        await updateController.checkUpdate(type: 'auto');
      },
    ));
    final ruleController = pluginsController;
    final checkRules =
        GStorage.getSetting(SettingsKeys.checkPluginUpdateOnStartup);
    _startDefaultPage();
    // The init route is replaced above. Present even an immediately completed
    // check only after the destination has acquired its initial focus.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      unawaited(runStartupRuleUpdateCheck(
        check: () =>
            ruleController.checkPluginUpdatesOnStartup(enabled: checkRules),
        update: () =>
            updateAllPluginsWithFeedback(ruleController, ensureCatalog: false),
      ));
    });
  }

  void _setupBackgroundDownloadNavigation() {
    final backgroundService = BackgroundDownloadService();

    backgroundService.onNavigateToDownloadRequested = () {
      Future.delayed(const Duration(milliseconds: 300), () {
        try {
          final navigationContext = rootNavigatorKey.currentContext;
          if (navigationContext == null || !navigationContext.mounted) return;
          final path = navigationContext.routeState(listen: false).uri.path;
          if (path.contains('/download')) return;
          navigationContext.pushNamed('/settings/download/');
        } catch (e) {
          KazumiLogger()
              .w('InitPage: failed to navigate to download page', error: e);
        }
      });
    };

    backgroundService.onNotificationPermissionRequired = () async {
      final result = await KazumiDialog.show<bool>(
        clickMaskDismiss: false,
        builder: (context) {
          return AlertDialog(
            title: const Text('需要通知权限'),
            content: const Text(
              '开启通知权限后，可以在后台下载时显示进度，并防止系统终止下载任务。\n\n'
              '如果拒绝，下载功能仍可使用，但在后台时可能被系统中断。',
            ),
            actions: [
              TextButton(
                onPressed: () => KazumiDialog.dismiss(popWith: false),
                child: TvButtonText(
                  '稍后再说',
                  color: Theme.of(context).colorScheme.outline,
                ),
              ),
              TextButton(
                onPressed: () => KazumiDialog.dismiss(popWith: true),
                child: const Text('允许'),
              ),
            ],
          );
        },
      );
      return result ?? false;
    };
  }

  Future<void> _initializeDownloads() async {
    _setupBackgroundDownloadNavigation();
    try {
      await downloadController.init();
    } catch (e) {
      KazumiLogger().e('InitPage: downloadController.init() failed', error: e);
    }
  }

  void _startDefaultPage() {
    final defaultStartupPage =
        GStorage.getSetting(SettingsKeys.defaultStartupPage);
    if (!mounted) {
      return;
    }
    context.navigate(defaultStartupPage);
  }

  // migrate collect from old version (favorites)
  Future<void> _migrateStorage() async {
    await collectController.migrateCollect();
  }

  Future<void> _loadShaders() async {
    await shaderAssetService.copyShadersToExternalDirectory();
  }

  Future<void> _webDavInit() async {
    bool webDavEnable = await GStorage.getSetting(SettingsKeys.webDavEnable);
    bool webDavEnableHistory =
        await GStorage.getSetting(SettingsKeys.webDavEnableHistory);
    if (webDavEnable) {
      var webDav = WebDav();
      KazumiLogger().i('WebDav: Starting WebDav initialization');
      try {
        await webDav.init();
        await widget.danmakuShieldSync.syncIfEnabled();
        if (webDavEnableHistory) {
          try {
            await webDav.syncHistory();
            KazumiLogger().i('WebDav: Completed syncing watch history');
          } catch (e, stackTrace) {
            KazumiLogger().w(
              'WebDav: automatic watch history sync failed',
              error: e,
              stackTrace: stackTrace,
            );
          }
        }
      } catch (e, stackTrace) {
        KazumiLogger().w(
          'WebDav: automatic initialization failed',
          error: e,
          stackTrace: stackTrace,
        );
      }
    }
  }

  Future<void> _bangumiInit() async {
    final bangumiEnable = GStorage.getSetting(SettingsKeys.bangumiSyncEnable);
    if (bangumiEnable) {
      final bangumi = BangumiSyncService();
      KazumiLogger().i('Bangumi: Starting Bangumi initialization');
      try {
        await bangumi.ping();
      } catch (e) {
        KazumiLogger().w(
          'Bangumi: initialization failed; keeping sync enabled for retry',
          error: e,
        );
        KazumiDialog.showToast(
          message:
              'Bangumi 暂未连接，同步设置已保留：${BangumiSyncService.describeError(e)}',
        );
      }
    }
  }

  Future<void> _checkRunningOnX11() async {
    if (!Platform.isLinux) {
      return;
    }
    bool isRunningOnX11 = await PlatformEnvironmentService.isRunningOnX11();
    if (isRunningOnX11) {
      await KazumiDialog.show(
        clickMaskDismiss: false,
        builder: (context) {
          return PopScope(
            canPop: false,
            child: AlertDialog(
              title: const Text('X11环境检测'),
              content: const Text(
                  '检测到您当前运行在X11环境下，Kazumi在X11环境下可能出现性能问题或界面异常，建议切换到Wayland以获得更好的体验。您是否希望在X11下继续使用Kazumi？'),
              actions: [
                TextButton(
                  onPressed: () {
                    exit(0);
                  },
                  child: TvButtonText(
                    '退出',
                    color: Theme.of(context).colorScheme.outline,
                  ),
                ),
                TextButton(
                  onPressed: () {
                    KazumiDialog.dismiss();
                  },
                  child: const Text('继续'),
                ),
              ],
            ),
          );
        },
      );
    }
  }

  Future<void> _showShortcutDialog() async {
    if (!Platform.isWindows) return;
    if (GStorage.getSetting(SettingsKeys.shortcutDialogShown)) {
      return;
    }

    final create = await KazumiDialog.show<bool>(
      clickMaskDismiss: false,
      builder: (context) => AlertDialog(
        title: const Text('创建桌面快捷方式'),
        content: const Text('是否在桌面创建 Kazumi 的快捷方式？'),
        actions: [
          TextButton(
            onPressed: () => KazumiDialog.dismiss(popWith: false),
            child: TvButtonText('暂不创建',
                color: Theme.of(context).colorScheme.outline),
          ),
          TextButton(
            onPressed: () => KazumiDialog.dismiss(popWith: true),
            child: const Text('创建'),
          ),
        ],
      ),
    );

    await GStorage.putSetting(SettingsKeys.shortcutDialogShown, true);
    if (create ?? false) {
      final success = await WindowsShortcut.createDesktopShortcut();
      KazumiDialog.showToast(message: success ? '桌面快捷方式已创建' : '桌面快捷方式创建失败');
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_rulesFailed) {
      return StartupView(message: '播放规则读取失败，原文件已保留', onRetry: _openLibrary);
    }
    return StartupView(message: _waitingForDownloads ? '正在恢复下载记录' : '正在读取播放规则');
  }
}

class StartupView extends StatefulWidget {
  const StartupView({super.key, required this.message, this.onRetry});
  final String message;
  final VoidCallback? onRetry;
  @override
  State<StartupView> createState() => _StartupViewState();
}

class _StartupViewState extends State<StartupView> {
  late final Timer _timer;
  bool _slow = false;

  @override
  void initState() {
    super.initState();
    _timer = Timer(const Duration(seconds: 10), () {
      if (widget.onRetry != null) return;
      setState(() => _slow = true);
      KazumiLogger().w('Startup: still waiting, ${widget.message}');
    });
  }

  @override
  void dispose() {
    _timer.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
        body: Center(
            child: Column(mainAxisSize: MainAxisSize.min, children: [
      Text(TvMode.enabled ? 'KazumiTV' : 'Kazumi',
          style: theme.textTheme.headlineMedium
              ?.copyWith(fontWeight: FontWeight.bold)),
      const SizedBox(height: 20),
      if (widget.onRetry == null)
        const SizedBox(width: 180, child: LinearProgressIndicator()),
      const SizedBox(height: 12),
      Text(widget.message),
      if (widget.onRetry != null)
        FilledButton(
            autofocus: true,
            onPressed: widget.onRetry,
            child: const Text('重试')),
      if (_slow && widget.onRetry == null && TvMode.enabled) ...[
        const Text('启动时间较长，可继续等待或退出后重新打开'),
        TextButton(
            autofocus: true,
            onPressed: () => SystemNavigator.pop(),
            child: const Text('退出')),
      ],
    ])));
  }
}
