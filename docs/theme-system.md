# Take A Look 多主题架构与桌面窗口特效接口指南

本文档说明 Take A Look V2 的多主题扩展接口、原生桌面窗口背景/动态透明桥接机制，以及在主分支保留的 Windows 稳定性修复。后续新增浅色主题、高对比度主题、半透明/Acrylic/液态玻璃主题等，均可基于本架构直接插拔，无需修改核心工作台代码。

---

## 1. 架构分层

```text
┌──────────────────────────────────────────────────────────────────────┐
│ UI Widgets (MainWorkbench / TitleBar / Workspace / Panels)           │
│  ├─ TalColorTokens.of(context)     语义色板（ThemeExtension）        │
│  ├─ TalWindowTheme.of(context)     窗口背景/透明策略（ThemeExtension）│
│  ├─ TalMotionTheme.of(context)     动画曲线与时长（ThemeExtension）   │
│  ├─ TalThemedWindowShell / TalThemedSurface  装饰器插槽              │
│  └─ TalThemeScope.of(context)      运行时切换主题与读取窗口状态       │
├──────────────────────────────────────────────────────────────────────┤
│ Theme Management (lib/src/theme/theme_registry.dart)                 │
│  ├─ TalThemeRegistry               主题注册表（默认含经典深色）       │
│  ├─ TalThemeController             状态管理、持久化与原生同步         │
│  └─ TalWindowEffectsBridge         可测试的原生窗口桥接接口           │
├──────────────────────────────────────────────────────────────────────┤
│ Native Desktop Plugin (plugins/tal_drag_preview + windows/runner)    │
│  ├─ MethodChannel: take_a_look/window_effects                        │
│  ├─ Windows: DWM Backdrop + WS_EX_LAYERED 动态不透明度 + 防闪白      │
│  ├─ macOS: NSVisualEffectView + NSWindow.alphaValue                  │
│  └─ Linux: 优雅降级返回 false                                        │
└──────────────────────────────────────────────────────────────────────┘
```

### 关键文件

- `lib/src/theme/theme_spec.dart`：主题定义接口与所有 `ThemeExtension` 数据模型。
- `lib/src/theme/theme_registry.dart`：主题注册表、持久化控制器、原生桥接、`TalThemeScope` 与 `TalThemedWindowShell` / `TalThemedSurface`。
- `lib/src/theme/material_theme.dart`：`buildTalTheme()`，将 `TalThemeDefinition` 编译为完整的 Material 3 `ThemeData`。
- `lib/src/app/bootstrap.dart`：首帧显示前读取已保存主题，提前设置窗口底色与原生 DWM 属性，杜绝启动闪白。
- `lib/src/app/app.dart`：`TakeALookApp` 接入 `TalThemeScope`、`WindowListener`（失焦/聚焦状态）与 `TalThemedWindowShell`。
- `lib/src/app/title_bar.dart`：当注册表存在 **2 个及以上** 主题时，自动在标题栏 `视图` 右侧呈现 `主题` 切换菜单；仅默认主题时菜单栏保持原样。

---

## 2. 已保留的桌面稳定性与原生透明修复

主分支保留了以下底层修复（与具体 UI 视觉风格解耦）：

1. **消除 Windows 多引擎启动崩溃**
   - 文件：`lib/src/workspace/workspace.dart`、`lib/src/workspace/detached_window_coordinator.dart`
   - 原因：Flutter Windows 3.50.x 的 `libANGLE` D3D11 渲染后端在启动时并发预热多个二级 Flutter 引擎（`detachedWindows.prewarm()`、`tabDragPreview.prewarm()`）会触发线程竞争导致 `0xC0000005` 崩溃，且在 WER 收集转储期间窗口会呈现白屏无响应。
   - 修复：在 Windows 上跳过自动后台 `prewarm()`（`!Platform.isWindows`），独立窗口与拖拽预览改为按需延迟创建。
2. **杜绝启动/重绘白屏与闪白**
   - 文件：`windows/runner/win32_window.cpp`、`lib/src/app/bootstrap.dart`
   - 修复：
     - `Win32Window::MessageHandler` 拦截 `WM_ERASEBKGND` 并直接返回 `1`，避免 Win32 默认白色画刷擦除背景。
     - `Win32Window::UpdateTheme` 启动初期默认开启 `DWMWA_USE_IMMERSIVE_DARK_MODE`，防止在浅色 Windows 系统上渲染出刺眼的亮白 DWM 背景（后续可由主题通过 `TalWindowTheme.darkMode` 动态切换为浅色）。
     - `launchWorkbench` 在 `firstFrameReady` 之后、`windowManager.show()` 之前完成原生窗口属性同步。
3. **Windows 动态透明与系统背景生效**
   - 文件：`plugins/tal_drag_preview/windows/tal_drag_preview_plugin.cpp`、`plugins/tal_drag_preview/windows/CMakeLists.txt`、`plugins/tal_drag_preview/macos/Classes/TalDragPreviewPlugin.swift`、`plugins/tal_drag_preview/linux/tal_drag_preview_plugin.cc`、`plugins/tal_drag_preview/lib/tal_drag_preview.dart`
   - 说明：由于 Flutter Windows Impeller OpenGLESSDF 默认使用不透明交换链，仅调用 `DWMWA_SYSTEMBACKDROP_TYPE` 无法透出桌面。插件将 DWM 背景/圆角/暗色模式与 `WS_EX_LAYERED` + `SetLayeredWindowAttributes(LWA_ALPHA)` 结合，并监听 `WM_ENTERSIZEMOVE` / `WM_EXITSIZEMOVE` 与 `WindowListener` 的 `onWindowFocus` / `onWindowBlur`，让任何启用了透明策略的主题都能在 Windows 上稳定生效。当不透明度为 `1.0` 时，插件会自动移除 `WS_EX_LAYERED` 标志以保持零额外合成开销。

---

## 3. 核心主题接口说明

### 3.1 `TalThemeDefinition`（主题插件基类）

每个主题继承 `TalThemeDefinition` 并提供以下成员：

| 成员 | 必填 | 说明 |
| --- | --- | --- |
| `id` | 是 | 稳定唯一 ID（如 `'classic-dark'`、`'daylight'`、`'acrylic-night'`），用于 `theme.json` 持久化 |
| `displayName` | 是 | 界面中显示的主题名称（如 `'经典深色'`） |
| `description` | 否 | 主题简介 |
| `colors` | 是 | `TalColorTokens` 完整语义色板（含控件、图表、语法高亮） |
| `brightness` | 否 | 默认取 `colors.brightness`，决定 Material 3 亮/暗配色与系统暗色模式 |
| `window` | 否 | `TalWindowTheme`，定义原生背景模式、动态透明度、圆角与暗色框架 |
| `motion` | 否 | `TalMotionTheme`，定义各类交互时长、缓动曲线与减弱动效开关 |
| `decorator` | 否 | `TalSurfaceDecorator`，用于给窗口外壳或特定 UI 表面包裹自定义视觉效果 |
| `pageTransitionsTheme` | 否 | 自定义路由转场动画 |
| `fontFamily` / `fontFamilyFallback` | 否 | 自定义字体族（默认 `JetBrains Mono` + `MiSans`） |
| `buildMaterialTheme(...)` | 否 | 默认委托给 `buildTalTheme()`，如需深度魔改 Material 组件样式可覆写 |

### 3.2 `TalWindowTheme` 与 `TalWindowBackdropMode`

```dart
enum TalWindowBackdropMode { solid, transparent, mica, acrylic, blur }
```

- `usesTransparentCanvas`：当 `backdropMode != TalWindowBackdropMode.solid` 时为 `true`，主窗口 `Scaffold` 与 `DockingWorkspace` 底色会自动切换为 `Colors.transparent`。
- `opacity`：窗口处于激活状态时的不透明度（安全夹紧区间 `[0.25, 1.0]`）。
- `dynamicOpacity`：设为 `true` 时，失焦自动切换到 `inactiveOpacity`（默认 `opacity - 0.06`），拖拽/缩放窗口时切换到 `interactingOpacity`（默认 `opacity - 0.08`）。

### 3.3 `TalSurfaceDecorator` 与 `TalSurfaceRole`

如果某个主题需要超出配色之外的材质层（例如高斯模糊、液态玻璃高光边框、纹理、氛围光晕等），实现 `TalSurfaceDecorator` 并在主题中返回即可：

- `decorateWindowShell(context, windowState: ..., child: ...)`：包裹主窗口与独立面板窗口顶层（由 `TalThemedWindowShell` 调用）。
- `decorateSurface(context, role: ..., child: ..., borderRadius: ..., highlighted: ...)`：按 `TalSurfaceRole`（`titleBar` / `toolbar` / `statusBar` / `panel` / `dialog` / `menu` / `popup` / `overlaySidebar` / `floatingPanel` / `dockPreview` / `notification`）包裹局部表面（由 `TalThemedSurface` 调用）。
- 默认主题使用 `TalIdentitySurfaceDecorator`，直接原样返回 `child`，零渲染开销。

---

## 4. 新增一个主题的完整步骤

### 步骤 1：编写主题类

在 `lib/src/theme/`（或单独的 `lib/src/theme/themes/` 目录）新建文件，例如 `acrylic_theme.dart`：

```dart
import 'package:material_ui/material_ui.dart';
import 'theme.dart';

final class TalAcrylicDarkTheme extends TalThemeDefinition {
  const TalAcrylicDarkTheme();

  @override
  String get id => 'acrylic-dark';

  @override
  String get displayName => '暗夜亚克力';

  @override
  String get description => '支持 Windows 动态透明与失焦自动柔和降透明度的深色主题';

  @override
  TalColorTokens get colors => TalColorTokens.classicDark.copyWith(
    accent: const Color(0xFF38BDF8),
    accentHover: const Color(0xFF56CCF2),
    accentPressed: const Color(0xFF0284C7),
  );

  @override
  TalWindowTheme get window => const TalWindowTheme(
    backdropMode: TalWindowBackdropMode.acrylic,
    tintColor: Color(0xCC12161E),
    darkMode: true,
    roundedCorners: true,
    opacity: 0.94,
    inactiveOpacity: 0.86,
    interactingOpacity: 0.82,
    dynamicOpacity: true,
  );
}
```

如果该主题还需要自定义外壳边框/高光或局部毛玻璃，再附带一个 `TalSurfaceDecorator`：

```dart
final class _AcrylicDecorator extends TalSurfaceDecorator {
  const _AcrylicDecorator();

  @override
  Widget decorateWindowShell(
    BuildContext context, {
    required TalWindowState windowState,
    required Widget child,
  }) {
    final borderColor = windowState.active
        ? Colors.white.withValues(alpha: 0.14)
        : Colors.white.withValues(alpha: 0.06);
    return DecoratedBox(
      position: DecorationPosition.foreground,
      decoration: BoxDecoration(border: Border.all(color: borderColor)),
      child: child,
    );
  }
}
```

### 步骤 2：在应用入口注册主题

在 `lib/main.dart` 创建共享的主题注册表并传入 `launchWorkbench` 与 `TakeALookApp`：

```dart
final registry = TalThemeRegistry(
  initialThemes: const [
    TalAcrylicDarkTheme(),
    // 继续追加更多主题...
  ],
);

Future<void> main(List<String> args) => launchWorkbench(
  args,
  themeRegistry: registry,
  appBuilder: (launch) => TakeALookApp(
    themes: registry.themes.where((t) => t.id != TalClassicDarkTheme.themeId).toList(),
    detachedPanel: launch?.panel,
    detachedPanels: launch?.groupPanels,
    secondaryWindowRole: launch?.role ?? SecondaryWindowRole.detachedPanel,
    enableBackend: launch == null,
    // ...
  ),
);
```

完成注册后：

1. 启动时 `launchWorkbench` 会自动读取 `theme.json` 中保存的主题 ID 并应用对应窗口底色与 DWM 属性。
2. 标题栏会自动在 `视图` 右侧出现 `主题` 菜单，点击即可实时热切换并持久化保存。
3. 任何业务组件都可以通过 `TalColorTokens.of(context)`、`TalWindowTheme.of(context)`、`TalMotionTheme.of(context)` 或 `TalThemeScope.of(context)` 响应主题变化。

### 步骤 3：运行时动态调节（可选）

如果后续需要提供“主题微调面板”（例如用户自行拖动不透明度滑块或临时开关动态透明），无需创建新主题类，直接调用：

```dart
final themeController = TalThemeScope.of(context);
await themeController.setWindowOverride(
  themeController.effectiveWindowTheme.copyWith(
    opacity: 0.88,
    dynamicOpacity: true,
  ),
);
```

传入 `null` 即可恢复主题默认窗口配置。

---

## 5. 原生通道协议参考（`take_a_look/window_effects`）

Dart 侧封装位于 `plugins/tal_drag_preview/lib/tal_drag_preview.dart` 中的 `TalWindowEffects`：

| 方向 | 方法名 | 参数 | 说明 |
| --- | --- | --- | --- |
| Dart → Native | `setWindowBackdrop` | `{mode, tintColor, darkMode, roundedCorners, opacity}` | 配置系统背景材质、暗色窗口框架、圆角与初始不透明度 |
| Dart → Native | `setWindowOpacity` | `{opacity}` | 动态调整窗口不透明度（`0.25..1.0`；Windows `1.0` 自动移除 `WS_EX_LAYERED`） |
| Native → Dart | `windowStateChanged` | `{active, interacting}` | 窗口拖拽/缩放（`WM_ENTERSIZEMOVE` / `WM_EXITSIZEMOVE`）状态回调 |

---

## 6. 持久化位置与格式

`TalThemeController` 将当前主题 ID 保存至与工作区布局相同的配置目录：

- Windows：`%APPDATA%\TakeALook\theme.json`
- macOS：`~/Library/Application Support/TakeALook/theme.json`
- Linux：`$XDG_CONFIG_HOME/TakeALook/theme.json`（或 `~/.config/TakeALook/theme.json`）

文件格式：

```json
{
  "version": 1,
  "themeId": "classic-dark"
}
```

若文件不存在、损坏，或其中记录的 `themeId` 已不再注册，控制器会自动安全回退到 `TalClassicDarkTheme`（`'classic-dark'`）。

---

## 7. 开发新主题时的注意事项与测试建议

1. **避免破坏默认主题契约**：`test/theme_test.dart`、`test/title_menu_test.dart` 与 `test/panel_responsiveness_test.dart` 会校验默认 `TalClassicDarkTheme` 的按钮色值、对比度（≥ 4.5）与布局尺寸，请保持 `TalClassicDarkTheme` 常量不变。
2. **禁止在装饰器中使用无限循环动画**：确保所有动画在有限时间内结束，避免阻塞 Widget 测试中的 `tester.pumpAndSettle()`。
3. **对比度与可读性**：新增浅色或高对比度主题时，请确保主按钮前景/背景以及正文/次要文字在 `background`、`surface`、`surfaceAlt` 上的 WCAG 对比度达到 4.5 以上。
4. **单元测试隔离**：测试自定义主题与动态透明策略时，请像 `test/theme_architecture_test.dart` 那样向 `TalThemeController` 注入自定义的 `TalWindowEffectsBridge` 和临时 `storageFile`，不要读写宿主系统的 `%APPDATA%` 或真实平台通道。
5. **参考历史原型分支**：早期的液态玻璃、高斯模糊与全局动画完整原型保存在分支 `feat/liquid-glass-effects` 上，后续开发玻璃质感主题时可直接参考其中的 `liquid_glass.dart`、`motion.dart` 与 `visual_effects.dart`。
