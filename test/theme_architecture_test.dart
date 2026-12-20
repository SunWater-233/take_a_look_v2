import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:take_a_look_v2/src/app/app.dart';
import 'package:take_a_look_v2/src/controller/controller.dart';
import 'package:take_a_look_v2/src/theme/theme.dart';

class _BackdropCall {
  const _BackdropCall({
    required this.mode,
    required this.tintColor,
    required this.darkMode,
    required this.roundedCorners,
    required this.opacity,
  });

  final TalWindowBackdropMode mode;
  final Color tintColor;
  final bool darkMode;
  final bool roundedCorners;
  final double opacity;
}

class _FakeWindowEffectsBridge extends TalWindowEffectsBridge {
  final List<_BackdropCall> backdropCalls = <_BackdropCall>[];
  final List<double> opacityCalls = <double>[];
  void Function(bool active, bool interacting)? stateHandler;

  @override
  Future<bool> setBackdrop({
    required TalWindowBackdropMode mode,
    required Color tintColor,
    required bool darkMode,
    required bool roundedCorners,
    required double opacity,
  }) async {
    backdropCalls.add(
      _BackdropCall(
        mode: mode,
        tintColor: tintColor,
        darkMode: darkMode,
        roundedCorners: roundedCorners,
        opacity: opacity,
      ),
    );
    return true;
  }

  @override
  Future<bool> setOpacity(double opacity) async {
    opacityCalls.add(opacity);
    return true;
  }

  @override
  void setWindowStateHandler(
    void Function(bool active, bool interacting)? handler,
  ) {
    stateHandler = handler;
  }

  void emitWindowState({required bool active, required bool interacting}) {
    stateHandler?.call(active, interacting);
  }
}

class _MarkerDecorator extends TalSurfaceDecorator {
  const _MarkerDecorator(this.shellKey);

  final Key shellKey;

  @override
  Widget decorateWindowShell(
    BuildContext context, {
    required TalWindowState windowState,
    required Widget child,
  }) => KeyedSubtree(key: shellKey, child: child);
}

class _SampleTranslucentTheme extends TalThemeDefinition {
  const _SampleTranslucentTheme({this.shellKey = const ValueKey('sample-shell')});

  final Key shellKey;

  @override
  String get id => 'sample-translucent';

  @override
  String get displayName => '测试半透明';

  @override
  String get description => '用于验证多主题接口与动态透明窗口桥接';

  @override
  TalColorTokens get colors => TalColorTokens.classicDark.copyWith(
    accent: const Color(0xFF38BDF8),
    background: const Color(0xFF0F172A),
  );

  @override
  TalWindowTheme get window => const TalWindowTheme(
    backdropMode: TalWindowBackdropMode.acrylic,
    tintColor: Color(0xCC0F172A),
    darkMode: true,
    roundedCorners: true,
    opacity: 0.92,
    inactiveOpacity: 0.84,
    interactingOpacity: 0.80,
    dynamicOpacity: true,
  );

  @override
  TalMotionTheme get motion => const TalMotionTheme(
    fastDuration: Duration(milliseconds: 90),
    layoutDuration: Duration(milliseconds: 180),
  );

  @override
  TalSurfaceDecorator get decorator => _MarkerDecorator(shellKey);
}

void main() {
  test('TalThemeRegistry manages built-in and custom themes safely', () {
    final registry = TalThemeRegistry();
    expect(registry.themes.map((t) => t.id), [TalClassicDarkTheme.themeId]);
    expect(registry.unregister(TalClassicDarkTheme.themeId), isFalse);

    const sample = _SampleTranslucentTheme();
    registry.register(sample);
    expect(registry.contains(sample.id), isTrue);
    expect(registry.byId(sample.id), same(sample));
    expect(registry.themes.length, 2);

    expect(registry.unregister(sample.id), isTrue);
    expect(registry.contains(sample.id), isFalse);
  });

  test('TalWindowTheme resolves static and dynamic window opacity', () {
    const solid = TalWindowTheme();
    expect(solid.usesTransparentCanvas, isFalse);
    expect(solid.resolveOpacity(const TalWindowState()), 1.0);
    expect(
      solid.resolveOpacity(const TalWindowState(active: false, interacting: true)),
      1.0,
    );

    const dynamicTheme = TalWindowTheme(
      backdropMode: TalWindowBackdropMode.acrylic,
      opacity: 0.90,
      inactiveOpacity: 0.82,
      interactingOpacity: 0.76,
      dynamicOpacity: true,
    );
    expect(dynamicTheme.usesTransparentCanvas, isTrue);
    expect(dynamicTheme.resolveOpacity(const TalWindowState()), closeTo(0.90, 1e-6));
    expect(
      dynamicTheme.resolveOpacity(const TalWindowState(active: false)),
      closeTo(0.82, 1e-6),
    );
    expect(
      dynamicTheme.resolveOpacity(
        const TalWindowState(active: true, interacting: true),
      ),
      closeTo(0.76, 1e-6),
    );

    const clamped = TalWindowTheme(opacity: 0.05);
    expect(clamped.resolveOpacity(const TalWindowState()), 0.25);
  });

  test('TalThemeController persists selection and drives native window bridge', () async {
    final tempDir = await Directory.systemTemp.createTemp('tal_theme_test_');
    addTearDown(() => tempDir.delete(recursive: true));
    final storageFile = File('${tempDir.path}${Platform.pathSeparator}theme.json');

    final bridge = _FakeWindowEffectsBridge();
    final registry = TalThemeRegistry(
      initialThemes: const [_SampleTranslucentTheme()],
    );
    final controller = TalThemeController(
      registry: registry,
      bridge: bridge,
      storageFile: storageFile,
    );
    addTearDown(controller.dispose);

    await controller.initialize(applyNativeEffects: true);
    expect(controller.currentThemeId, TalClassicDarkTheme.themeId);
    expect(bridge.backdropCalls, hasLength(1));
    expect(bridge.backdropCalls.single.mode, TalWindowBackdropMode.solid);
    expect(bridge.backdropCalls.single.opacity, 1.0);

    final switched = await controller.selectTheme('sample-translucent');
    expect(switched, isTrue);
    expect(controller.currentThemeId, 'sample-translucent');
    expect(bridge.backdropCalls, hasLength(2));
    expect(bridge.backdropCalls.last.mode, TalWindowBackdropMode.acrylic);
    expect(bridge.backdropCalls.last.opacity, closeTo(0.92, 1e-6));

    // Native window blur and drag/resize notifications drive dynamic opacity.
    bridge.emitWindowState(active: false, interacting: false);
    expect(bridge.opacityCalls.last, closeTo(0.84, 1e-6));

    bridge.emitWindowState(active: true, interacting: true);
    expect(bridge.opacityCalls.last, closeTo(0.80, 1e-6));

    bridge.emitWindowState(active: true, interacting: false);
    expect(bridge.opacityCalls.last, closeTo(0.92, 1e-6));

    // Runtime window override re-applies backdrop cleanly.
    await controller.setWindowOverride(
      const TalWindowTheme(
        backdropMode: TalWindowBackdropMode.transparent,
        opacity: 0.86,
      ),
    );
    expect(bridge.backdropCalls.last.mode, TalWindowBackdropMode.transparent);
    expect(bridge.backdropCalls.last.opacity, closeTo(0.86, 1e-6));

    // Fresh controller restores persisted theme ID from theme.json.
    final reloaded = TalThemeController(
      registry: TalThemeRegistry(
        initialThemes: const [_SampleTranslucentTheme()],
      ),
      bridge: _FakeWindowEffectsBridge(),
      storageFile: storageFile,
    );
    addTearDown(reloaded.dispose);
    await reloaded.load();
    expect(reloaded.currentThemeId, 'sample-translucent');
  });

  testWidgets(
    'view menu hides theme submenu when only the default theme is registered',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final appController = TakeALookController(backendCommand: (_, _) async {});
      addTearDown(appController.dispose);
      final themeController = TalThemeController(
        bridge: _FakeWindowEffectsBridge(),
      );
      addTearDown(themeController.dispose);

      await tester.pumpWidget(
        TalThemeScope(
          controller: themeController,
          child: AnimatedBuilder(
            animation: themeController,
            builder: (context, _) => MaterialApp(
              theme: themeController.buildThemeData(),
              home: TalThemedWindowShell(
                child: Scaffold(
                  body: TalWindowTitleBar(controller: appController),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('主题'), findsNothing);
    },
  );

  testWidgets(
    'theme scope exposes theme switcher when multiple themes are registered and applies custom theme hooks',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final appController = TakeALookController(backendCommand: (_, _) async {});
      addTearDown(appController.dispose);
      final bridge = _FakeWindowEffectsBridge();
      const shellKey = ValueKey<String>('custom-theme-shell');
      final tempDir = Directory.systemTemp.createTempSync('tal_theme_widget_');
      addTearDown(() => tempDir.deleteSync(recursive: true));
      final themeController = TalThemeController(
        registry: TalThemeRegistry(
          initialThemes: const [_SampleTranslucentTheme(shellKey: shellKey)],
        ),
        bridge: bridge,
        storageFile: File('${tempDir.path}${Platform.pathSeparator}theme.json'),
      );
      addTearDown(themeController.dispose);
      await tester.runAsync(
        () => themeController.initialize(applyNativeEffects: true),
      );

      await tester.pumpWidget(
        TalThemeScope(
          controller: themeController,
          child: AnimatedBuilder(
            animation: themeController,
            builder: (context, _) => MaterialApp(
              theme: themeController.buildThemeData(),
              home: TalThemedWindowShell(
                child: Scaffold(
                  body: TalWindowTitleBar(controller: appController),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(shellKey), findsNothing);
      expect(find.text('主题'), findsOneWidget);

      await tester.tap(find.text('主题'));
      await tester.pumpAndSettle();
      expect(find.text('经典深色'), findsOneWidget);
      expect(find.text('测试半透明'), findsOneWidget);

      await tester.tap(find.text('测试半透明'));
      await tester.pumpAndSettle();

      expect(themeController.currentThemeId, 'sample-translucent');
      expect(find.byKey(shellKey), findsOneWidget);
      final scaffoldContext = tester.element(find.byType(Scaffold).first);
      expect(
        TalColorTokens.of(scaffoldContext).accent,
        const Color(0xFF38BDF8),
      );
      expect(
        TalWindowTheme.of(scaffoldContext).backdropMode,
        TalWindowBackdropMode.acrylic,
      );
      expect(
        TalMotionTheme.of(scaffoldContext).layoutDuration,
        const Duration(milliseconds: 180),
      );
      expect(bridge.backdropCalls.last.mode, TalWindowBackdropMode.acrylic);
    },
  );
}
