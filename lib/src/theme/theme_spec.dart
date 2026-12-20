import 'dart:ui' show lerpDouble;

import 'package:material_ui/material_ui.dart';

import 'interaction.dart';
import 'material_theme.dart';
import 'tokens.dart';

/// Native desktop window backdrop strategy supported by `tal_drag_preview`.
///
/// - [solid]: standard opaque window surface (default).
/// - [transparent]: translucent client area without OS backdrop blur.
/// - [mica]: Windows 11 Mica / macOS under-window material.
/// - [acrylic]: Windows 11/10 Acrylic / macOS HUD material.
/// - [blur]: OS behind-window Gaussian blur.
enum TalWindowBackdropMode {
  solid,
  transparent,
  mica,
  acrylic,
  blur;

  /// Wire identifier understood by the native desktop plugin channel.
  String get nativeName => name;
}

/// Live host-window interaction state reported by native window listeners.
@immutable
class TalWindowState {
  const TalWindowState({this.active = true, this.interacting = false});

  /// Whether the window currently has foreground focus.
  final bool active;

  /// Whether the user is actively moving or resizing the window.
  final bool interacting;

  TalWindowState copyWith({bool? active, bool? interacting}) => TalWindowState(
    active: active ?? this.active,
    interacting: interacting ?? this.interacting,
  );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is TalWindowState &&
          active == other.active &&
          interacting == other.interacting;

  @override
  int get hashCode => Object.hash(active, interacting);

  @override
  String toString() =>
      'TalWindowState(active: $active, interacting: $interacting)';
}

/// Native desktop window backdrop and dynamic opacity policy for a theme.
///
/// On Windows, [backdropMode] configures DWM (`DWMWA_USE_IMMERSIVE_DARK_MODE`,
/// `DWMWA_WINDOW_CORNER_PREFERENCE`, `DWMWA_SYSTEMBACKDROP_TYPE` / fallback
/// `SetWindowCompositionAttribute`), and [resolveOpacity] drives
/// `WS_EX_LAYERED` + `SetLayeredWindowAttributes` (`LWA_ALPHA`) dynamically.
@immutable
class TalWindowTheme extends ThemeExtension<TalWindowTheme> {
  const TalWindowTheme({
    this.backdropMode = TalWindowBackdropMode.solid,
    this.tintColor = TalColors.background,
    this.darkMode = true,
    this.roundedCorners = true,
    this.opacity = 1.0,
    this.inactiveOpacity,
    this.interactingOpacity,
    this.dynamicOpacity = false,
  });

  final TalWindowBackdropMode backdropMode;

  /// Native window tint/fallback color (ARGB).
  final Color tintColor;

  /// Controls Windows DWM immersive dark mode and dark title/border metrics.
  final bool darkMode;

  /// Requests rounded top-level window corners on Windows 11+.
  final bool roundedCorners;

  /// Base window opacity when active (`0.25` to `1.0`).
  final double opacity;

  /// Optional opacity when the window loses focus and [dynamicOpacity] is true.
  final double? inactiveOpacity;

  /// Optional opacity while dragging/resizing and [dynamicOpacity] is true.
  final double? interactingOpacity;

  /// Enables live opacity adjustments in response to [TalWindowState] changes.
  final bool dynamicOpacity;

  /// Whether Flutter's root scaffold/workspace canvas should remain transparent
  /// so the OS backdrop or custom shell decoration can show through.
  bool get usesTransparentCanvas => backdropMode != TalWindowBackdropMode.solid;

  static TalWindowTheme of(BuildContext context) =>
      Theme.of(context).extension<TalWindowTheme>() ?? const TalWindowTheme();

  /// Resolves the effective window alpha for the given [state], clamped to the
  /// safe interactive range `[0.25, 1.0]`.
  double resolveOpacity(TalWindowState state) {
    final base = opacity.clamp(0.25, 1.0).toDouble();
    if (!dynamicOpacity) return base;
    if (state.interacting) {
      return (interactingOpacity ?? (base - 0.08)).clamp(0.25, 1.0).toDouble();
    }
    if (!state.active) {
      return (inactiveOpacity ?? (base - 0.06)).clamp(0.25, 1.0).toDouble();
    }
    return base;
  }

  @override
  TalWindowTheme copyWith({
    TalWindowBackdropMode? backdropMode,
    Color? tintColor,
    bool? darkMode,
    bool? roundedCorners,
    double? opacity,
    double? inactiveOpacity,
    double? interactingOpacity,
    bool? dynamicOpacity,
  }) {
    return TalWindowTheme(
      backdropMode: backdropMode ?? this.backdropMode,
      tintColor: tintColor ?? this.tintColor,
      darkMode: darkMode ?? this.darkMode,
      roundedCorners: roundedCorners ?? this.roundedCorners,
      opacity: opacity ?? this.opacity,
      inactiveOpacity: inactiveOpacity ?? this.inactiveOpacity,
      interactingOpacity: interactingOpacity ?? this.interactingOpacity,
      dynamicOpacity: dynamicOpacity ?? this.dynamicOpacity,
    );
  }

  @override
  TalWindowTheme lerp(covariant TalWindowTheme? other, double t) {
    if (other == null) return this;
    return TalWindowTheme(
      backdropMode: t < 0.5 ? backdropMode : other.backdropMode,
      tintColor: Color.lerp(tintColor, other.tintColor, t) ?? tintColor,
      darkMode: t < 0.5 ? darkMode : other.darkMode,
      roundedCorners: t < 0.5 ? roundedCorners : other.roundedCorners,
      opacity: lerpDouble(opacity, other.opacity, t) ?? opacity,
      inactiveOpacity: lerpDouble(inactiveOpacity, other.inactiveOpacity, t),
      interactingOpacity: lerpDouble(
        interactingOpacity,
        other.interactingOpacity,
        t,
      ),
      dynamicOpacity: t < 0.5 ? dynamicOpacity : other.dynamicOpacity,
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is TalWindowTheme &&
          backdropMode == other.backdropMode &&
          tintColor == other.tintColor &&
          darkMode == other.darkMode &&
          roundedCorners == other.roundedCorners &&
          opacity == other.opacity &&
          inactiveOpacity == other.inactiveOpacity &&
          interactingOpacity == other.interactingOpacity &&
          dynamicOpacity == other.dynamicOpacity;

  @override
  int get hashCode => Object.hash(
    backdropMode,
    tintColor,
    darkMode,
    roundedCorners,
    opacity,
    inactiveOpacity,
    interactingOpacity,
    dynamicOpacity,
  );
}

/// Complete semantic color palette exposed via `Theme.of(context)`.
///
/// Themes override these tokens instead of mutating static [TalColors] values.
@immutable
class TalColorTokens extends ThemeExtension<TalColorTokens> {
  const TalColorTokens({
    required this.brightness,
    required this.accent,
    required this.accentHover,
    required this.accentPressed,
    required this.onAccent,
    required this.success,
    required this.info,
    required this.warning,
    required this.error,
    required this.errorContainer,
    required this.background,
    required this.surface,
    required this.surfaceAlt,
    required this.input,
    required this.hover,
    required this.selection,
    required this.border,
    required this.panelBorder,
    required this.controlBorder,
    required this.borderSoft,
    required this.text,
    required this.heading,
    required this.muted,
    required this.disabled,
    required this.gridMajor,
    required this.gridMinor,
    required this.shadow,
    required this.chartSeries,
    required this.chartPresets,
    required this.chartHighlight,
    required this.syntaxKeyword,
    required this.syntaxType,
    required this.syntaxNumber,
    required this.syntaxString,
    required this.syntaxComment,
    required this.syntaxPreprocessor,
  });

  /// Default palette matching the classic dark Take A Look workstation.
  static const classicDark = TalColorTokens(
    brightness: Brightness.dark,
    accent: TalColors.accent,
    accentHover: TalColors.accentHover,
    accentPressed: TalColors.accentPressed,
    onAccent: TalColors.onAccent,
    success: TalColors.success,
    info: TalColors.info,
    warning: TalColors.warning,
    error: TalColors.error,
    errorContainer: TalColors.errorContainer,
    background: TalColors.background,
    surface: TalColors.surface,
    surfaceAlt: TalColors.surfaceAlt,
    input: TalColors.input,
    hover: TalColors.hover,
    selection: TalColors.selection,
    border: TalColors.border,
    panelBorder: TalColors.panelBorder,
    controlBorder: TalColors.controlBorder,
    borderSoft: TalColors.borderSoft,
    text: TalColors.text,
    heading: TalColors.heading,
    muted: TalColors.muted,
    disabled: TalColors.disabled,
    gridMajor: TalColors.gridMajor,
    gridMinor: TalColors.gridMinor,
    shadow: TalColors.shadow,
    chartSeries: TalChartColors.series,
    chartPresets: TalChartColors.presets,
    chartHighlight: TalChartColors.highlight,
    syntaxKeyword: TalSyntaxColors.keyword,
    syntaxType: TalSyntaxColors.type,
    syntaxNumber: TalSyntaxColors.number,
    syntaxString: TalSyntaxColors.string,
    syntaxComment: TalSyntaxColors.comment,
    syntaxPreprocessor: TalSyntaxColors.preprocessor,
  );

  final Brightness brightness;
  final Color accent;
  final Color accentHover;
  final Color accentPressed;
  final Color onAccent;
  final Color success;
  final Color info;
  final Color warning;
  final Color error;
  final Color errorContainer;
  final Color background;
  final Color surface;
  final Color surfaceAlt;
  final Color input;
  final Color hover;
  final Color selection;
  final Color border;
  final Color panelBorder;
  final Color controlBorder;
  final Color borderSoft;
  final Color text;
  final Color heading;
  final Color muted;
  final Color disabled;
  final Color gridMajor;
  final Color gridMinor;
  final Color shadow;
  final List<Color> chartSeries;
  final List<Color> chartPresets;
  final Color chartHighlight;
  final Color syntaxKeyword;
  final Color syntaxType;
  final Color syntaxNumber;
  final Color syntaxString;
  final Color syntaxComment;
  final Color syntaxPreprocessor;

  static TalColorTokens of(BuildContext context) =>
      Theme.of(context).extension<TalColorTokens>() ?? classicDark;

  @override
  TalColorTokens copyWith({
    Brightness? brightness,
    Color? accent,
    Color? accentHover,
    Color? accentPressed,
    Color? onAccent,
    Color? success,
    Color? info,
    Color? warning,
    Color? error,
    Color? errorContainer,
    Color? background,
    Color? surface,
    Color? surfaceAlt,
    Color? input,
    Color? hover,
    Color? selection,
    Color? border,
    Color? panelBorder,
    Color? controlBorder,
    Color? borderSoft,
    Color? text,
    Color? heading,
    Color? muted,
    Color? disabled,
    Color? gridMajor,
    Color? gridMinor,
    Color? shadow,
    List<Color>? chartSeries,
    List<Color>? chartPresets,
    Color? chartHighlight,
    Color? syntaxKeyword,
    Color? syntaxType,
    Color? syntaxNumber,
    Color? syntaxString,
    Color? syntaxComment,
    Color? syntaxPreprocessor,
  }) {
    return TalColorTokens(
      brightness: brightness ?? this.brightness,
      accent: accent ?? this.accent,
      accentHover: accentHover ?? this.accentHover,
      accentPressed: accentPressed ?? this.accentPressed,
      onAccent: onAccent ?? this.onAccent,
      success: success ?? this.success,
      info: info ?? this.info,
      warning: warning ?? this.warning,
      error: error ?? this.error,
      errorContainer: errorContainer ?? this.errorContainer,
      background: background ?? this.background,
      surface: surface ?? this.surface,
      surfaceAlt: surfaceAlt ?? this.surfaceAlt,
      input: input ?? this.input,
      hover: hover ?? this.hover,
      selection: selection ?? this.selection,
      border: border ?? this.border,
      panelBorder: panelBorder ?? this.panelBorder,
      controlBorder: controlBorder ?? this.controlBorder,
      borderSoft: borderSoft ?? this.borderSoft,
      text: text ?? this.text,
      heading: heading ?? this.heading,
      muted: muted ?? this.muted,
      disabled: disabled ?? this.disabled,
      gridMajor: gridMajor ?? this.gridMajor,
      gridMinor: gridMinor ?? this.gridMinor,
      shadow: shadow ?? this.shadow,
      chartSeries: chartSeries ?? this.chartSeries,
      chartPresets: chartPresets ?? this.chartPresets,
      chartHighlight: chartHighlight ?? this.chartHighlight,
      syntaxKeyword: syntaxKeyword ?? this.syntaxKeyword,
      syntaxType: syntaxType ?? this.syntaxType,
      syntaxNumber: syntaxNumber ?? this.syntaxNumber,
      syntaxString: syntaxString ?? this.syntaxString,
      syntaxComment: syntaxComment ?? this.syntaxComment,
      syntaxPreprocessor: syntaxPreprocessor ?? this.syntaxPreprocessor,
    );
  }

  @override
  TalColorTokens lerp(covariant TalColorTokens? other, double t) {
    if (other == null) return this;
    Color mix(Color a, Color b) => Color.lerp(a, b, t) ?? a;
    return TalColorTokens(
      brightness: t < 0.5 ? brightness : other.brightness,
      accent: mix(accent, other.accent),
      accentHover: mix(accentHover, other.accentHover),
      accentPressed: mix(accentPressed, other.accentPressed),
      onAccent: mix(onAccent, other.onAccent),
      success: mix(success, other.success),
      info: mix(info, other.info),
      warning: mix(warning, other.warning),
      error: mix(error, other.error),
      errorContainer: mix(errorContainer, other.errorContainer),
      background: mix(background, other.background),
      surface: mix(surface, other.surface),
      surfaceAlt: mix(surfaceAlt, other.surfaceAlt),
      input: mix(input, other.input),
      hover: mix(hover, other.hover),
      selection: mix(selection, other.selection),
      border: mix(border, other.border),
      panelBorder: mix(panelBorder, other.panelBorder),
      controlBorder: mix(controlBorder, other.controlBorder),
      borderSoft: mix(borderSoft, other.borderSoft),
      text: mix(text, other.text),
      heading: mix(heading, other.heading),
      muted: mix(muted, other.muted),
      disabled: mix(disabled, other.disabled),
      gridMajor: mix(gridMajor, other.gridMajor),
      gridMinor: mix(gridMinor, other.gridMinor),
      shadow: mix(shadow, other.shadow),
      chartSeries: t < 0.5 ? chartSeries : other.chartSeries,
      chartPresets: t < 0.5 ? chartPresets : other.chartPresets,
      chartHighlight: mix(chartHighlight, other.chartHighlight),
      syntaxKeyword: mix(syntaxKeyword, other.syntaxKeyword),
      syntaxType: mix(syntaxType, other.syntaxType),
      syntaxNumber: mix(syntaxNumber, other.syntaxNumber),
      syntaxString: mix(syntaxString, other.syntaxString),
      syntaxComment: mix(syntaxComment, other.syntaxComment),
      syntaxPreprocessor: mix(syntaxPreprocessor, other.syntaxPreprocessor),
    );
  }
}

/// Shared motion timings and curves customizable per theme.
@immutable
class TalMotionTheme extends ThemeExtension<TalMotionTheme> {
  const TalMotionTheme({
    this.fastDuration = const Duration(milliseconds: 120),
    this.normalDuration = const Duration(milliseconds: 200),
    this.layoutDuration = const Duration(milliseconds: 220),
    this.emphasisDuration = const Duration(milliseconds: 280),
    this.standardCurve = Curves.easeOutCubic,
    this.emphasizedCurve = Curves.easeOutCubic,
    this.exitCurve = Curves.easeInCubic,
    this.reducedMotion = false,
  });

  final Duration fastDuration;
  final Duration normalDuration;
  final Duration layoutDuration;
  final Duration emphasisDuration;
  final Curve standardCurve;
  final Curve emphasizedCurve;
  final Curve exitCurve;
  final bool reducedMotion;

  static TalMotionTheme of(BuildContext context) =>
      Theme.of(context).extension<TalMotionTheme>() ?? const TalMotionTheme();

  /// Resolves [base] respecting platform `disableAnimations` and [reducedMotion].
  Duration resolveDuration(BuildContext context, Duration base) {
    if (reducedMotion || MediaQuery.disableAnimationsOf(context)) {
      return Duration.zero;
    }
    return base;
  }

  @override
  TalMotionTheme copyWith({
    Duration? fastDuration,
    Duration? normalDuration,
    Duration? layoutDuration,
    Duration? emphasisDuration,
    Curve? standardCurve,
    Curve? emphasizedCurve,
    Curve? exitCurve,
    bool? reducedMotion,
  }) {
    return TalMotionTheme(
      fastDuration: fastDuration ?? this.fastDuration,
      normalDuration: normalDuration ?? this.normalDuration,
      layoutDuration: layoutDuration ?? this.layoutDuration,
      emphasisDuration: emphasisDuration ?? this.emphasisDuration,
      standardCurve: standardCurve ?? this.standardCurve,
      emphasizedCurve: emphasizedCurve ?? this.emphasizedCurve,
      exitCurve: exitCurve ?? this.exitCurve,
      reducedMotion: reducedMotion ?? this.reducedMotion,
    );
  }

  @override
  TalMotionTheme lerp(covariant TalMotionTheme? other, double t) =>
      other == null || t < 0.5 ? this : other;
}

/// Semantic UI surface slots exposed to [TalSurfaceDecorator].
enum TalSurfaceRole {
  windowShell,
  titleBar,
  toolbar,
  statusBar,
  panel,
  dialog,
  menu,
  popup,
  overlaySidebar,
  floatingPanel,
  dockPreview,
  notification,
}

/// Extension hook allowing a theme to wrap or decorate window/surface regions
/// (for example adding custom glass rims, blur filters, textures, or elevation)
/// without modifying core workbench widgets.
abstract class TalSurfaceDecorator {
  const TalSurfaceDecorator();

  /// Wraps the top-level window content (`MainWorkbench` / `DetachedPanelWindow`).
  Widget decorateWindowShell(
    BuildContext context, {
    required TalWindowState windowState,
    required Widget child,
  }) => child;

  /// Wraps an individual UI surface slot identified by [role].
  Widget decorateSurface(
    BuildContext context, {
    required TalSurfaceRole role,
    required Widget child,
    BorderRadius? borderRadius,
    bool highlighted = false,
  }) => child;
}

/// Zero-overhead no-op decorator used by the default Classic Dark theme.
final class TalIdentitySurfaceDecorator extends TalSurfaceDecorator {
  const TalIdentitySurfaceDecorator();
}

/// `ThemeExtension` carrying the active theme's [TalSurfaceDecorator] and metadata.
@immutable
class TalSurfaceTheme extends ThemeExtension<TalSurfaceTheme> {
  const TalSurfaceTheme({
    this.themeId = TalClassicDarkTheme.themeId,
    this.decorator = const TalIdentitySurfaceDecorator(),
  });

  final String themeId;
  final TalSurfaceDecorator decorator;

  static TalSurfaceTheme of(BuildContext context) =>
      Theme.of(context).extension<TalSurfaceTheme>() ?? const TalSurfaceTheme();

  @override
  TalSurfaceTheme copyWith({String? themeId, TalSurfaceDecorator? decorator}) =>
      TalSurfaceTheme(
        themeId: themeId ?? this.themeId,
        decorator: decorator ?? this.decorator,
      );

  @override
  TalSurfaceTheme lerp(covariant TalSurfaceTheme? other, double t) =>
      other == null || t < 0.5 ? this : other;
}

/// Complete pluggable theme definition for Take A Look.
///
/// Subclass this to create a new theme (e.g. Light, High Contrast, Acrylic,
/// Liquid Glass) and register it in [TalThemeRegistry].
abstract class TalThemeDefinition {
  const TalThemeDefinition();

  /// Stable machine identifier used for persistence (e.g. `'classic-dark'`).
  String get id;

  /// Human-readable display name shown in theme pickers.
  String get displayName;

  /// Short description of the theme's visual style.
  String get description => '';

  /// Overall light/dark brightness of the theme.
  Brightness get brightness => colors.brightness;

  /// Semantic color tokens for surfaces, controls, charts, and syntax.
  TalColorTokens get colors;

  /// Native desktop window backdrop and dynamic opacity policy.
  TalWindowTheme get window => TalWindowTheme(
    tintColor: colors.background,
    darkMode: brightness == Brightness.dark,
  );

  /// Motion timings and curves for this theme.
  TalMotionTheme get motion => const TalMotionTheme();

  /// Optional window and surface decorator hooks.
  TalSurfaceDecorator get decorator => const TalIdentitySurfaceDecorator();

  /// Optional custom route transition theme.
  PageTransitionsTheme? get pageTransitionsTheme => null;

  /// Optional custom font family overrides.
  String get fontFamily => talFontFamily;
  List<String> get fontFamilyFallback => talFontFamilyFallback;

  /// Builds the Flutter [ThemeData] for the given [inputMode].
  ///
  /// Override this only when a theme needs custom Material component styles
  /// beyond [colors], [window], [motion], and [decorator].
  ThemeData buildMaterialTheme({
    TalInputMode inputMode = TalInputMode.mouseKeyboard,
    TalWindowTheme? windowOverride,
  }) => buildTalTheme(
    inputMode: inputMode,
    theme: this,
    windowOverride: windowOverride,
  );
}

/// Built-in default Classic Dark theme preserving the original workstation UI.
final class TalClassicDarkTheme extends TalThemeDefinition {
  const TalClassicDarkTheme();

  static const String themeId = 'classic-dark';

  @override
  String get id => themeId;

  @override
  String get displayName => '经典深色';

  @override
  String get description => 'Take A Look 默认深色工程工作台主题';

  @override
  TalColorTokens get colors => TalColorTokens.classicDark;
}
