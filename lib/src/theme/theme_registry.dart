import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:material_ui/material_ui.dart';
import 'package:tal_drag_preview/tal_drag_preview.dart';

import 'interaction.dart';
import 'theme_spec.dart';

/// Abstraction over native desktop window backdrop and dynamic opacity APIs.
///
/// Production code uses [NativeTalWindowEffectsBridge], which talks to
/// `plugins/tal_drag_preview` (`take_a_look/window_effects`). Tests can inject
/// a fake bridge to assert native backdrop and opacity calls deterministically.
abstract class TalWindowEffectsBridge {
  const TalWindowEffectsBridge();

  Future<bool> setBackdrop({
    required TalWindowBackdropMode mode,
    required Color tintColor,
    required bool darkMode,
    required bool roundedCorners,
    required double opacity,
  });

  Future<bool> setOpacity(double opacity);

  void setWindowStateHandler(
    void Function(bool active, bool interacting)? handler,
  );
}

/// Default desktop bridge delegating to [TalWindowEffects].
final class NativeTalWindowEffectsBridge extends TalWindowEffectsBridge {
  const NativeTalWindowEffectsBridge();

  @override
  Future<bool> setBackdrop({
    required TalWindowBackdropMode mode,
    required Color tintColor,
    required bool darkMode,
    required bool roundedCorners,
    required double opacity,
  }) {
    if (kIsWeb ||
        !(Platform.isWindows || Platform.isMacOS || Platform.isLinux)) {
      return Future<bool>.value(false);
    }
    return TalWindowEffects.setBackdrop(
      mode: mode.nativeName,
      tintColor: tintColor.toARGB32(),
      darkMode: darkMode,
      roundedCorners: roundedCorners,
      opacity: opacity,
    );
  }

  @override
  Future<bool> setOpacity(double opacity) {
    if (kIsWeb ||
        !(Platform.isWindows || Platform.isMacOS || Platform.isLinux)) {
      return Future<bool>.value(false);
    }
    return TalWindowEffects.setOpacity(opacity);
  }

  @override
  void setWindowStateHandler(
    void Function(bool active, bool interacting)? handler,
  ) {
    if (kIsWeb ||
        !(Platform.isWindows || Platform.isMacOS || Platform.isLinux)) {
      return;
    }
    TalWindowEffects.setWindowStateHandler(handler);
  }
}

/// Ordered registry of available [TalThemeDefinition] implementations.
class TalThemeRegistry {
  TalThemeRegistry({
    TalThemeDefinition defaultTheme = const TalClassicDarkTheme(),
    Iterable<TalThemeDefinition> initialThemes = const <TalThemeDefinition>[],
  }) : _defaultThemeId = defaultTheme.id {
    register(defaultTheme);
    registerAll(initialThemes);
  }

  final String _defaultThemeId;
  final Map<String, TalThemeDefinition> _themes =
      <String, TalThemeDefinition>{};

  /// Ordered read-only list of all registered themes.
  List<TalThemeDefinition> get themes =>
      List<TalThemeDefinition>.unmodifiable(_themes.values);

  /// Fallback theme used when a persisted or requested theme ID is unavailable.
  TalThemeDefinition get defaultTheme => _themes[_defaultThemeId]!;

  bool contains(String id) => _themes.containsKey(id);

  TalThemeDefinition? byId(String id) => _themes[id];

  /// Registers or replaces a theme by its [TalThemeDefinition.id].
  void register(TalThemeDefinition theme) {
    _themes[theme.id] = theme;
  }

  /// Registers multiple themes in iteration order.
  void registerAll(Iterable<TalThemeDefinition> themes) {
    for (final theme in themes) {
      register(theme);
    }
  }

  /// Removes a non-default theme by [id]. Returns `true` if removed.
  bool unregister(String id) {
    if (id == _defaultThemeId) return false;
    return _themes.remove(id) != null;
  }
}

/// Manages active theme selection, persistence, and native window effect sync.
class TalThemeController extends ChangeNotifier {
  TalThemeController({
    TalThemeRegistry? registry,
    String? initialThemeId,
    TalWindowEffectsBridge bridge = const NativeTalWindowEffectsBridge(),
    File? storageFile,
  }) : registry = registry ?? TalThemeRegistry(),
       _bridge = bridge,
       _storageFile = storageFile {
    final resolved = initialThemeId == null
        ? this.registry.defaultTheme
        : this.registry.byId(initialThemeId) ?? this.registry.defaultTheme;
    _currentTheme = resolved;
  }

  final TalThemeRegistry registry;
  final TalWindowEffectsBridge _bridge;
  final File? _storageFile;

  late TalThemeDefinition _currentTheme;
  TalWindowTheme? _windowOverride;
  TalWindowState _windowState = const TalWindowState();
  bool _nativeEffectsEnabled = false;
  bool _windowStateListenerBound = false;
  double? _lastAppliedOpacity;

  TalThemeDefinition get currentTheme => _currentTheme;
  String get currentThemeId => _currentTheme.id;
  TalWindowState get windowState => _windowState;

  /// Effective window theme (active theme's window policy or runtime override).
  TalWindowTheme get effectiveWindowTheme =>
      _windowOverride ?? _currentTheme.window;

  /// Effective window opacity for the current [windowState].
  double get effectiveWindowOpacity =>
      effectiveWindowTheme.resolveOpacity(_windowState);

  /// Builds the Flutter [ThemeData] for the active theme and [inputMode].
  ThemeData buildThemeData({
    TalInputMode inputMode = TalInputMode.mouseKeyboard,
  }) => _currentTheme.buildMaterialTheme(
    inputMode: inputMode,
    windowOverride: _windowOverride,
  );

  /// Loads persisted theme selection and optionally binds native window effects.
  Future<void> initialize({bool applyNativeEffects = true}) async {
    await load();
    if (applyNativeEffects) {
      _nativeEffectsEnabled = true;
      _bindWindowStateListener();
      await applyNativeWindowTheme();
    }
  }

  /// Loads persisted theme ID from disk without modifying native window state.
  Future<void> load() async {
    try {
      final file = _resolveStorageFile();
      if (file == null || !await file.exists()) return;
      final raw = jsonDecode(await file.readAsString());
      if (raw is! Map) return;
      final id = raw['themeId'];
      if (id is String) {
        final match = registry.byId(id);
        if (match != null && match.id != _currentTheme.id) {
          _currentTheme = match;
          notifyListeners();
        }
      }
    } catch (_) {
      // Ignore corrupt or inaccessible theme settings; stay on default theme.
    }
  }

  /// Registers a theme at runtime and optionally switches to it immediately.
  Future<void> registerTheme(
    TalThemeDefinition theme, {
    bool activate = false,
  }) async {
    registry.register(theme);
    if (activate) {
      await selectTheme(theme.id);
    } else if (_currentTheme.id == theme.id) {
      _currentTheme = theme;
      notifyListeners();
      if (_nativeEffectsEnabled) {
        await applyNativeWindowTheme();
      }
    } else {
      notifyListeners();
    }
  }

  /// Switches the active theme by [themeId], persists the choice, and pushes
  /// the new theme's native window backdrop and opacity to the desktop host.
  Future<bool> selectTheme(String themeId, {bool persist = true}) async {
    final next = registry.byId(themeId);
    if (next == null) return false;
    final changed = next.id != _currentTheme.id || !identical(next, _currentTheme);
    _currentTheme = next;
    _lastAppliedOpacity = null;
    if (changed) notifyListeners();
    if (_nativeEffectsEnabled) {
      await applyNativeWindowTheme();
    }
    if (persist) {
      await save();
    }
    return true;
  }

  /// Applies an optional runtime [TalWindowTheme] override (for example from a
  /// user opacity slider or backdrop toggle) on top of the active theme.
  Future<void> setWindowOverride(TalWindowTheme? override) async {
    if (_windowOverride == override) return;
    _windowOverride = override;
    _lastAppliedOpacity = null;
    notifyListeners();
    if (_nativeEffectsEnabled) {
      await applyNativeWindowTheme();
    }
  }

  /// Updates live window focus/interaction state and refreshes native dynamic
  /// window opacity when the active [TalWindowTheme.dynamicOpacity] is enabled.
  void updateWindowState({bool? active, bool? interacting}) {
    final next = _windowState.copyWith(
      active: active,
      interacting: interacting,
    );
    if (next == _windowState) return;
    _windowState = next;
    notifyListeners();
    if (_nativeEffectsEnabled) {
      final targetOpacity = effectiveWindowOpacity;
      if (_lastAppliedOpacity == null ||
          (_lastAppliedOpacity! - targetOpacity).abs() > 0.002) {
        _lastAppliedOpacity = targetOpacity;
        unawaited(_bridge.setOpacity(targetOpacity));
      }
    }
  }

  /// Pushes the active [effectiveWindowTheme] and resolved opacity to the host.
  Future<bool> applyNativeWindowTheme() async {
    final windowTheme = effectiveWindowTheme;
    final opacity = windowTheme.resolveOpacity(_windowState);
    _lastAppliedOpacity = opacity;
    return _bridge.setBackdrop(
      mode: windowTheme.backdropMode,
      tintColor: windowTheme.tintColor,
      darkMode: windowTheme.darkMode,
      roundedCorners: windowTheme.roundedCorners,
      opacity: opacity,
    );
  }

  /// Persists the currently active theme ID to `TakeALook/theme.json`.
  Future<void> save() async {
    try {
      final file = _resolveStorageFile();
      if (file == null) return;
      await file.parent.create(recursive: true);
      final payload = jsonEncode(<String, Object?>{
        'version': 1,
        'themeId': _currentTheme.id,
      });
      await file.writeAsString(payload);
    } catch (_) {
      // Persistence errors must never interrupt UI theme switching.
    }
  }

  void _bindWindowStateListener() {
    if (_windowStateListenerBound) return;
    _windowStateListenerBound = true;
    _bridge.setWindowStateHandler((active, interacting) {
      updateWindowState(active: active, interacting: interacting);
    });
  }

  File? _resolveStorageFile() {
    if (_storageFile != null) return _storageFile;
    if (kIsWeb) return null;
    final environment = Platform.environment;
    final String basePath;
    if (Platform.isWindows) {
      basePath = environment['APPDATA'] ?? Directory.current.path;
    } else if (Platform.isMacOS) {
      final home = environment['HOME'] ?? Directory.current.path;
      basePath =
          '$home${Platform.pathSeparator}Library${Platform.pathSeparator}Application Support';
    } else {
      final home = environment['HOME'] ?? Directory.current.path;
      basePath =
          environment['XDG_CONFIG_HOME'] ??
          '$home${Platform.pathSeparator}.config';
    }
    return File(
      '$basePath${Platform.pathSeparator}TakeALook${Platform.pathSeparator}theme.json',
    );
  }

  @override
  void dispose() {
    if (_windowStateListenerBound) {
      _bridge.setWindowStateHandler(null);
      _windowStateListenerBound = false;
    }
    super.dispose();
  }
}

/// Exposes [TalThemeController] to the widget tree.
class TalThemeScope extends InheritedNotifier<TalThemeController> {
  const TalThemeScope({
    required TalThemeController controller,
    required super.child,
    super.key,
  }) : super(notifier: controller);

  static TalThemeController? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<TalThemeScope>()?.notifier;

  static TalThemeController of(BuildContext context) {
    final controller = maybeOf(context);
    assert(controller != null, 'No TalThemeScope found in context.');
    return controller!;
  }
}

/// Applies the active theme's [TalSurfaceDecorator.decorateWindowShell] hook.
///
/// For [TalClassicDarkTheme] (`TalIdentitySurfaceDecorator`), this returns
/// [child] directly with zero extra render layers.
class TalThemedWindowShell extends StatelessWidget {
  const TalThemedWindowShell({required this.child, super.key});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final surfaceTheme = TalSurfaceTheme.of(context);
    final windowState =
        TalThemeScope.maybeOf(context)?.windowState ?? const TalWindowState();
    return surfaceTheme.decorator.decorateWindowShell(
      context,
      windowState: windowState,
      child: child,
    );
  }
}

/// Applies the active theme's [TalSurfaceDecorator.decorateSurface] hook for [role].
///
/// For [TalClassicDarkTheme] (`TalIdentitySurfaceDecorator`), this returns
/// [child] directly with zero extra render layers.
class TalThemedSurface extends StatelessWidget {
  const TalThemedSurface({
    required this.role,
    required this.child,
    this.borderRadius,
    this.highlighted = false,
    super.key,
  });

  final TalSurfaceRole role;
  final Widget child;
  final BorderRadius? borderRadius;
  final bool highlighted;

  @override
  Widget build(BuildContext context) {
    final surfaceTheme = TalSurfaceTheme.of(context);
    return surfaceTheme.decorator.decorateSurface(
      context,
      role: role,
      child: child,
      borderRadius: borderRadius,
      highlighted: highlighted,
    );
  }
}
