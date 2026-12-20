import 'package:material_ui/material_ui.dart';

import 'interaction.dart';
import 'menus.dart';
import 'theme_spec.dart';
import 'tokens.dart';

/// Local visual state shared by buttons that behave like a selected toggle.
///
/// The base shape, typography, density, and disabled state still come from
/// [ThemeData.outlinedButtonTheme]; this style only supplies the selected surface and
/// accent border.
final ButtonStyle talSelectedOutlinedButtonStyle = ButtonStyle(
  backgroundColor: const WidgetStatePropertyAll(TalColors.selection),
  side: const WidgetStatePropertyAll(BorderSide(color: TalColors.accent)),
);

/// Feedback for actions with a successfully configured file or directory.
final ButtonStyle talSuccessOutlinedButtonStyle = ButtonStyle(
  foregroundColor: const WidgetStatePropertyAll(TalColors.success),
  backgroundColor: WidgetStatePropertyAll(
    TalColors.success.withValues(alpha: 0.12),
  ),
  overlayColor: WidgetStatePropertyAll(
    TalColors.success.withValues(alpha: 0.12),
  ),
  side: const WidgetStatePropertyAll(BorderSide(color: TalColors.success)),
);

ButtonStyle talCaptionButtonStyle(TalUiTheme ui, {required bool close}) {
  final size = Size(ui.touchOptimized ? 48 : 44, ui.titleButtonHeight);
  bool highlighted(Set<WidgetState> states) =>
      states.contains(WidgetState.hovered) ||
      states.contains(WidgetState.focused) ||
      states.contains(WidgetState.pressed);

  return ButtonStyle(
    minimumSize: WidgetStatePropertyAll(size),
    maximumSize: WidgetStatePropertyAll(size),
    overlayColor: const WidgetStatePropertyAll(Colors.transparent),
    foregroundColor: WidgetStateProperty.resolveWith(
      (states) =>
          close && highlighted(states) ? TalColors.onAccent : TalColors.text,
    ),
    backgroundColor: WidgetStateProperty.resolveWith((states) {
      if (!highlighted(states)) {
        return Colors.transparent;
      }
      if (!close) {
        return TalColors.hover;
      }
      return states.contains(WidgetState.pressed)
          ? TalColors.accentPressed
          : TalColors.accent;
    }),
    shape: WidgetStatePropertyAll(
      RoundedRectangleBorder(borderRadius: ui.controlRadius),
    ),
  );
}

ThemeData buildTalTheme({
  TalInputMode inputMode = TalInputMode.mouseKeyboard,
  TalThemeDefinition theme = const TalClassicDarkTheme(),
  TalWindowTheme? windowOverride,
}) {
  final ui = TalUiTheme(inputMode: inputMode);
  final colors = theme.colors;
  final window = windowOverride ?? theme.window;
  final motion = theme.motion;
  final surfaceTheme = TalSurfaceTheme(
    themeId: theme.id,
    decorator: theme.decorator,
  );
  final fontFamily = theme.fontFamily;
  final fontFamilyFallback = theme.fontFamilyFallback;
  final controlBorder = BorderSide(color: colors.controlBorder);
  final radius = ui.controlRadius;
  final bodyStyle = talBody.copyWith(
    color: colors.text,
    fontFamily: fontFamily,
    fontFamilyFallback: fontFamilyFallback,
  );
  final buttonTextStyle = WidgetStatePropertyAll(
    bodyStyle.copyWith(fontWeight: FontWeight.w400),
  );
  final controlSize = WidgetStatePropertyAll(Size(0, ui.controlHeight));
  final controlMaximumSize = WidgetStatePropertyAll(
    Size(double.infinity, ui.controlHeight),
  );
  final menuShape = RoundedRectangleBorder(
    borderRadius: ui.menuRadius,
    side: controlBorder,
  );
  final menuStyle = talContextMenuStyle.copyWith(
    backgroundColor: WidgetStatePropertyAll(colors.surfaceAlt),
    shadowColor: WidgetStatePropertyAll(colors.shadow),
    minimumSize: WidgetStatePropertyAll(Size(ui.menuMinWidth, 0)),
    shape: WidgetStatePropertyAll(menuShape),
  );
  final colorScheme = ColorScheme(
    brightness: theme.brightness,
    primary: colors.accent,
    onPrimary: colors.onAccent,
    primaryContainer: colors.selection,
    onPrimaryContainer: colors.text,
    secondary: colors.muted,
    onSecondary: colors.background,
    secondaryContainer: colors.surfaceAlt,
    onSecondaryContainer: colors.text,
    tertiary: colors.info,
    onTertiary: colors.background,
    tertiaryContainer: colors.surfaceAlt,
    onTertiaryContainer: colors.text,
    surface: colors.surface,
    onSurface: colors.text,
    onSurfaceVariant: colors.muted,
    surfaceDim: colors.background,
    surfaceBright: colors.hover,
    surfaceContainerLowest: colors.input,
    surfaceContainerLow: colors.background,
    surfaceContainer: colors.surface,
    surfaceContainerHigh: colors.surfaceAlt,
    surfaceContainerHighest: colors.hover,
    surfaceTint: Colors.transparent,
    outline: colors.controlBorder,
    outlineVariant: colors.borderSoft,
    error: colors.error,
    onError: colors.background,
    errorContainer: colors.errorContainer,
    onErrorContainer: colors.text,
    inverseSurface: colors.text,
    onInverseSurface: colors.background,
    inversePrimary: colors.accentPressed,
    shadow: colors.shadow,
    scrim: colors.shadow,
  );
  final base = ThemeData(
    brightness: theme.brightness,
    useMaterial3: true,
    fontFamily: fontFamily,
    fontFamilyFallback: fontFamilyFallback,
    scaffoldBackgroundColor: colors.background,
    colorScheme: colorScheme,
    pageTransitionsTheme: theme.pageTransitionsTheme,
  );

  return base.copyWith(
    extensions: <ThemeExtension<dynamic>>[
      ui,
      colors,
      window,
      motion,
      surfaceTheme,
    ],
    splashColor: colors.accent.withAlpha(28),
    hoverColor: colors.hover,
    disabledColor: colors.disabled,
    dividerColor: colors.border,
    textSelectionTheme: TextSelectionThemeData(
      cursorColor: colors.accent,
      selectionColor: colors.accent.withValues(alpha: 0.25),
      selectionHandleColor: colors.accent,
    ),
    menuTheme: MenuThemeData(style: menuStyle),
    menuButtonTheme: MenuButtonThemeData(
      style: talContextMenuButtonStyle.copyWith(
        minimumSize: WidgetStatePropertyAll(
          Size(ui.menuMinWidth, ui.menuItemHeight),
        ),
        maximumSize: WidgetStatePropertyAll(
          Size(double.infinity, ui.menuItemHeight),
        ),
        foregroundColor: WidgetStateProperty.resolveWith(
          (states) => states.contains(WidgetState.disabled)
              ? colors.muted
              : colors.text,
        ),
        backgroundColor: WidgetStateProperty.resolveWith(
          (states) =>
              states.contains(WidgetState.hovered) ||
                  states.contains(WidgetState.focused) ||
                  states.contains(WidgetState.pressed)
              ? colors.hover
              : Colors.transparent,
        ),
        visualDensity: VisualDensity.standard,
      ),
    ),
    dialogTheme: DialogThemeData(
      backgroundColor: colors.surface,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: ui.dialogRadius,
        side: ui.touchOptimized ? BorderSide.none : controlBorder,
      ),
      constraints: BoxConstraints(maxWidth: ui.dialogMaxWidth),
      titleTextStyle: TextStyle(
        color: colors.heading,
        fontFamily: fontFamily,
        fontFamilyFallback: fontFamilyFallback,
        fontSize: ui.touchOptimized ? 24 : 18,
      ),
      contentTextStyle: base.textTheme.bodyMedium?.copyWith(
        color: colors.text,
        fontSize: ui.touchOptimized ? 16 : 13,
      ),
    ),
    popupMenuTheme: PopupMenuThemeData(
      color: colors.surfaceAlt,
      surfaceTintColor: Colors.transparent,
      shadowColor: colors.shadow,
      elevation: 8,
      shape: menuShape,
      menuPadding: const EdgeInsets.symmetric(vertical: 4),
      textStyle: TextStyle(
        color: colors.text,
        fontFamily: fontFamily,
        fontFamilyFallback: fontFamilyFallback,
        fontSize: 13.5,
      ),
      labelTextStyle: WidgetStateProperty.resolveWith(
        (states) => TextStyle(
          color: states.contains(WidgetState.disabled)
              ? colors.muted
              : colors.text,
          fontFamily: fontFamily,
          fontFamilyFallback: fontFamilyFallback,
          fontSize: 13.5,
        ),
      ),
    ),
    textTheme: base.textTheme.apply(
      bodyColor: colors.text,
      displayColor: colors.heading,
      fontFamily: fontFamily,
      fontFamilyFallback: fontFamilyFallback,
    ),
    tooltipTheme: TooltipThemeData(
      waitDuration: const Duration(milliseconds: 500),
      decoration: BoxDecoration(
        color: colors.surfaceAlt,
        borderRadius: radius,
        border: Border.fromBorderSide(controlBorder),
      ),
      textStyle: TextStyle(
        color: colors.text,
        fontSize: 13,
        fontFamily: fontFamily,
        fontFamilyFallback: fontFamilyFallback,
      ),
    ),
    inputDecorationTheme: InputDecorationTheme(
      isDense: !ui.touchOptimized,
      filled: true,
      fillColor: colors.input,
      hintStyle: TextStyle(color: colors.muted, fontSize: 13),
      labelStyle: TextStyle(color: colors.muted, fontSize: 13),
      contentPadding: ui.fieldPadding,
      border: OutlineInputBorder(borderRadius: radius, borderSide: controlBorder),
      enabledBorder: OutlineInputBorder(
        borderRadius: radius,
        borderSide: controlBorder,
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: radius,
        borderSide: BorderSide(color: colors.accent),
      ),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: ButtonStyle(
        minimumSize: controlSize,
        maximumSize: controlMaximumSize,
        visualDensity: VisualDensity.standard,
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        padding: WidgetStatePropertyAll(
          EdgeInsets.symmetric(horizontal: ui.controlHorizontalPadding),
        ),
        foregroundColor: WidgetStateProperty.resolveWith(
          (states) => states.contains(WidgetState.disabled)
              ? colors.disabled
              : colors.onAccent,
        ),
        overlayColor: const WidgetStatePropertyAll(Colors.transparent),
        backgroundColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.disabled)) {
            return colors.surfaceAlt;
          }
          if (states.contains(WidgetState.pressed)) {
            return colors.accentPressed;
          }
          if (states.contains(WidgetState.hovered)) {
            return colors.accentHover;
          }
          return colors.accent;
        }),
        shape: WidgetStatePropertyAll(
          RoundedRectangleBorder(borderRadius: radius),
        ),
        textStyle: buttonTextStyle,
      ),
    ),
    textButtonTheme: TextButtonThemeData(
      style: ButtonStyle(
        overlayColor: const WidgetStatePropertyAll(Colors.transparent),
        minimumSize: controlSize,
        maximumSize: controlMaximumSize,
        visualDensity: VisualDensity.standard,
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        padding: WidgetStatePropertyAll(
          EdgeInsets.symmetric(horizontal: ui.controlHorizontalPadding),
        ),
        foregroundColor: WidgetStateProperty.resolveWith(
          (states) => states.contains(WidgetState.disabled)
              ? colors.disabled
              : colors.text,
        ),
        backgroundColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.disabled)) {
            return Colors.transparent;
          }
          return states.contains(WidgetState.hovered) ||
                  states.contains(WidgetState.focused) ||
                  states.contains(WidgetState.pressed)
              ? colors.hover
              : Colors.transparent;
        }),
        shape: WidgetStatePropertyAll(
          RoundedRectangleBorder(borderRadius: radius),
        ),
        textStyle: buttonTextStyle,
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: ButtonStyle(
        overlayColor: const WidgetStatePropertyAll(Colors.transparent),
        minimumSize: controlSize,
        maximumSize: controlMaximumSize,
        visualDensity: VisualDensity.standard,
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        padding: WidgetStatePropertyAll(
          EdgeInsets.symmetric(horizontal: ui.controlHorizontalPadding),
        ),
        foregroundColor: WidgetStateProperty.resolveWith(
          (states) => states.contains(WidgetState.disabled)
              ? colors.disabled
              : colors.text,
        ),
        backgroundColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.disabled)) {
            return colors.surfaceAlt;
          }
          return states.contains(WidgetState.hovered) ||
                  states.contains(WidgetState.focused) ||
                  states.contains(WidgetState.pressed)
              ? colors.hover
              : colors.surfaceAlt;
        }),
        side: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.disabled)) {
            return BorderSide(color: colors.borderSoft);
          }
          return BorderSide(
            color: states.contains(WidgetState.focused)
                ? colors.accent
                : states.contains(WidgetState.hovered)
                ? colors.muted
                : colors.controlBorder,
          );
        }),
        shape: WidgetStatePropertyAll(
          RoundedRectangleBorder(borderRadius: radius),
        ),
        textStyle: buttonTextStyle,
      ),
    ),
    iconButtonTheme: IconButtonThemeData(
      style: ButtonStyle(
        overlayColor: const WidgetStatePropertyAll(Colors.transparent),
        minimumSize: WidgetStatePropertyAll(Size.square(ui.iconButtonSize)),
        maximumSize: WidgetStatePropertyAll(Size.square(ui.iconButtonSize)),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        visualDensity: VisualDensity.standard,
        padding: const WidgetStatePropertyAll(EdgeInsets.zero),
        foregroundColor: WidgetStateProperty.resolveWith(
          (states) => states.contains(WidgetState.disabled)
              ? colors.disabled
              : colors.text,
        ),
        backgroundColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.disabled)) {
            return Colors.transparent;
          }
          return states.contains(WidgetState.hovered) ||
                  states.contains(WidgetState.focused) ||
                  states.contains(WidgetState.pressed)
              ? colors.hover
              : Colors.transparent;
        }),
        shape: const WidgetStatePropertyAll(
          RoundedRectangleBorder(
            borderRadius: BorderRadius.all(Radius.circular(5)),
          ),
        ),
      ),
    ),
    checkboxTheme: CheckboxThemeData(
      materialTapTargetSize: ui.touchOptimized
          ? MaterialTapTargetSize.padded
          : MaterialTapTargetSize.shrinkWrap,
      visualDensity: ui.touchOptimized
          ? VisualDensity.standard
          : VisualDensity.compact,
      fillColor: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.disabled)) {
          return colors.surfaceAlt;
        }
        return states.contains(WidgetState.selected)
            ? colors.accent
            : colors.input;
      }),
      checkColor: WidgetStateProperty.resolveWith(
        (states) => states.contains(WidgetState.disabled)
            ? colors.disabled
            : colors.onAccent,
      ),
      side: controlBorder,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(3)),
    ),
    dropdownMenuTheme: DropdownMenuThemeData(menuStyle: menuStyle),
  );
}
