#include "include/tal_drag_preview/tal_drag_preview_plugin.h"

#include <flutter/method_channel.h>
#include <flutter/plugin_registrar_windows.h>
#include <flutter/standard_method_codec.h>
#include <windows.h>
#include <commctrl.h>
#include <directmanipulation.h>
#include <dwmapi.h>

#include <array>
#include <cstdint>
#include <memory>
#include <optional>
#include <string>

#ifndef DWMWA_USE_IMMERSIVE_DARK_MODE
#define DWMWA_USE_IMMERSIVE_DARK_MODE 20
#endif

#ifndef DWMWA_WINDOW_CORNER_PREFERENCE
#define DWMWA_WINDOW_CORNER_PREFERENCE 33
#endif

#ifndef DWMWA_SYSTEMBACKDROP_TYPE
#define DWMWA_SYSTEMBACKDROP_TYPE 38
#endif

namespace {

class PlotTrackpad {
 public:
  explicit PlotTrackpad(flutter::PluginRegistrarWindows* registrar)
      : channel_(registrar->messenger(), "take_a_look/plot_trackpad",
                 &flutter::StandardMethodCodec::GetInstance()) {
    channel_.SetMethodCallHandler(
        [this, registrar](const auto& call, auto result) {
          const auto* enabled = std::get_if<bool>(call.arguments());
          if (call.method_name() != "setCapture" || enabled == nullptr) {
            result->NotImplemented();
            return;
          }
          SetCapture(registrar->GetView()->GetNativeWindow(), *enabled);
          result->Success();
        });
  }

  ~PlotTrackpad() {
    // The engine has already detached its messenger when it deletes plugins.
    // The engine disposes the channel handler as part of its own teardown.
    SetCapture(nullptr, false);
  }

 private:
  using RegisterTouchpad = BOOL(WINAPI*)(HWND, BOOL);
  using ReadTouchpadFrame = BOOL(WINAPI*)(UINT32, UINT32*, POINTER_TOUCH_INFO*);

  static FARPROC TouchpadFunction(const char* name, WORD ordinal) {
    const HMODULE user32 = GetModuleHandleW(L"user32.dll");
    const auto function = GetProcAddress(user32, name);
    return function ? function
                    : GetProcAddress(user32, MAKEINTRESOURCEA(ordinal));
  }

  void SetCapture(HWND view, bool enabled) {
    if ((window_ != nullptr) == enabled) return;
    // Resolve at runtime so older Windows versions retain Flutter's gestures.
    // These APIs are also published as ordinal-only exports by User32.
    static const auto register_touchpad = reinterpret_cast<RegisterTouchpad>(
        TouchpadFunction("RegisterTouchpadCapableWindow", 2689));
    if (enabled) {
      if (!read_frame_ || !register_touchpad ||
          !SetWindowSubclass(view, WindowProc, 0,
                             reinterpret_cast<DWORD_PTR>(this))) {
        return;
      }
      if (!register_touchpad(view, TRUE)) {
        RemoveWindowSubclass(view, WindowProc, 0);
        return;
      }
      window_ = view;
    } else {
      RemoveWindowSubclass(window_, WindowProc, 0);
      register_touchpad(window_, FALSE);
      window_ = nullptr;
      last_frame_.reset();
    }
  }

  static LRESULT CALLBACK WindowProc(HWND window, UINT message, WPARAM wparam,
                                     LPARAM lparam, UINT_PTR, DWORD_PTR data) {
    auto* self = reinterpret_cast<PlotTrackpad*>(data);
    switch (message) {
      case WM_POINTERDOWN:
      case WM_POINTERUPDATE:
      case WM_POINTERUP:
      case WM_POINTERLEAVE:
      case WM_POINTERCAPTURECHANGED:
      case DM_POINTERHITTEST: {
        const UINT32 pointer = GET_POINTERID_WPARAM(wparam);
        POINTER_INPUT_TYPE type;
        if (!GetPointerType(pointer, &type) || type != PT_TOUCHPAD) break;
        // With raw contacts enabled, keep Flutter's Direct Manipulation from
        // interpreting the same gesture a second time.
        if (message == WM_POINTERDOWN || message == WM_POINTERUPDATE) {
          self->SendFrame(window, pointer);
        } else if (message != DM_POINTERHITTEST) {
          self->EndGesture();
        }
        return 0;
      }
      case WM_NCDESTROY:
        RemoveWindowSubclass(window, WindowProc, 0);
        self->window_ = nullptr;
        self->last_frame_.reset();
        break;
    }
    return DefSubclassProc(window, message, wparam, lparam);
  }

  void SendFrame(HWND window, UINT32 pointer) {
    std::array<POINTER_TOUCH_INFO, 2> contacts{};
    UINT32 count = static_cast<UINT32>(contacts.size());
    if (!read_frame_(pointer, &count, contacts.data()) ||
        count != contacts.size()) {
      EndGesture();
      return;
    }
    const auto& first = contacts[0].pointerInfo;
    const auto& second = contacts[1].pointerInfo;
    if (!(first.pointerFlags & POINTER_FLAG_INCONTACT) ||
        !(second.pointerFlags & POINTER_FLAG_INCONTACT)) {
      EndGesture();
      return;
    }
    if (last_frame_ == first.frameId) return;
    last_frame_ = first.frameId;

    POINT cursor = first.ptPixelLocation;
    ScreenToClient(window, &cursor);
    const double pixel_ratio = GetDpiForWindow(window) / 96.0;
    // HIMETRIC is 0.01 mm. Convert physical motion to 96-DPI logical pixels.
    constexpr double kHimetricToLogical = 96.0 / 2540.0;
    const auto a = first.ptHimetricLocation;
    const auto b = second.ptHimetricLocation;
    using flutter::EncodableValue;
    channel_.InvokeMethod(
        "contacts", std::make_unique<EncodableValue>(flutter::EncodableList{
                        EncodableValue(cursor.x / pixel_ratio),
                        EncodableValue(cursor.y / pixel_ratio),
                        EncodableValue((a.x + b.x) * 0.5 * kHimetricToLogical),
                        EncodableValue((a.y + b.y) * 0.5 * kHimetricToLogical),
                        EncodableValue((b.x - a.x) * kHimetricToLogical),
                        EncodableValue((b.y - a.y) * kHimetricToLogical),
                    }));
  }

  void EndGesture() {
    if (!last_frame_) return;
    last_frame_.reset();
    channel_.InvokeMethod("contacts", nullptr);
  }

  const ReadTouchpadFrame read_frame_ = reinterpret_cast<ReadTouchpadFrame>(
      TouchpadFunction("GetPointerFrameTouchpadInfo", 2693));
  flutter::MethodChannel<flutter::EncodableValue> channel_;
  HWND window_ = nullptr;
  std::optional<UINT32> last_frame_;
};

class TalDragPreviewPlugin : public flutter::Plugin {
 public:
  explicit TalDragPreviewPlugin(flutter::PluginRegistrarWindows* registrar)
      : registrar_(registrar),
        trackpad_(registrar),
        effects_channel_(registrar->messenger(), "take_a_look/window_effects",
                         &flutter::StandardMethodCodec::GetInstance()) {
    window_proc_id_ = registrar_->RegisterTopLevelWindowProcDelegate(
        [this](HWND hwnd, UINT message, WPARAM wparam,
               LPARAM lparam) -> std::optional<LRESULT> {
          return HandleWindowMessage(hwnd, message, wparam, lparam);
        });
    effects_channel_.SetMethodCallHandler(
        [this](const auto& call, auto result) {
          HandleEffectsMethodCall(call, std::move(result));
        });
    RestoreForegroundFocusAfterCreation();
  }

  ~TalDragPreviewPlugin() override {
    destroying_ = true;
    registrar_->UnregisterTopLevelWindowProcDelegate(window_proc_id_);
  }

  bool SetWindowOpacity(double opacity) {
    const HWND window = GetRootWindow();
    if (window == nullptr) return false;
    const double clamped = opacity < 0.25 ? 0.25 : (opacity > 1.0 ? 1.0 : opacity);
    LONG_PTR ex_style = GetWindowLongPtr(window, GWL_EXSTYLE);
    if (clamped >= 0.999) {
      if ((ex_style & WS_EX_LAYERED) != 0) {
        SetLayeredWindowAttributes(window, 0, 255, LWA_ALPHA);
        SetWindowLongPtr(window, GWL_EXSTYLE, ex_style & ~WS_EX_LAYERED);
      }
      return true;
    }
    if ((ex_style & WS_EX_LAYERED) == 0) {
      SetWindowLongPtr(window, GWL_EXSTYLE, ex_style | WS_EX_LAYERED);
    }
    const BYTE alpha = static_cast<BYTE>(clamped * 255.0 + 0.5);
    return SetLayeredWindowAttributes(window, 0, alpha, LWA_ALPHA) != FALSE;
  }

  bool SetWindowBackdrop(const std::string& mode, uint32_t tint_argb,
                         bool dark_mode, bool rounded_corners,
                         double opacity) {
    const HWND window = GetRootWindow();
    if (window == nullptr) return false;
    backdrop_configured_ = true;
    translucent_backdrop_ = (mode != "solid");

    const BOOL immersive_dark = dark_mode ? TRUE : FALSE;
    DwmSetWindowAttribute(window, DWMWA_USE_IMMERSIVE_DARK_MODE,
                          &immersive_dark, sizeof(immersive_dark));

    // DWMWCP_ROUND = 2, DWMWCP_DEFAULT = 0.
    const DWORD corner_pref = rounded_corners ? 2 : 0;
    DwmSetWindowAttribute(window, DWMWA_WINDOW_CORNER_PREFERENCE, &corner_pref,
                          sizeof(corner_pref));

    const uint32_t a = (tint_argb >> 24) & 0xFF;
    const uint32_t r = (tint_argb >> 16) & 0xFF;
    const uint32_t g = (tint_argb >> 8) & 0xFF;
    const uint32_t b = tint_argb & 0xFF;
    const uint32_t abgr = (a << 24) | (b << 16) | (g << 8) | r;
    const uint32_t acrylic_abgr =
        ((a == 0 ? 1u : a) << 24) | (b << 16) | (g << 8) | r;

    constexpr int kAccentDisabled = 0;
    constexpr int kAccentTransparentGradient = 2;
    constexpr int kAccentBlurBehind = 3;
    constexpr int kAccentAcrylicBlurBehind = 4;

    constexpr DWORD kBackdropNone = 1;
    constexpr DWORD kBackdropMainWindow = 2;       // Mica
    constexpr DWORD kBackdropTransientWindow = 3;  // Acrylic

    if (mode == "solid") {
      SetAccentPolicy(window, kAccentDisabled, 0, 0);
      DwmSetWindowAttribute(window, DWMWA_SYSTEMBACKDROP_TYPE, &kBackdropNone,
                            sizeof(kBackdropNone));
      const MARGINS shadow_margin = {0, 0, 1, 0};
      DwmExtendFrameIntoClientArea(window, &shadow_margin);
      SetWindowOpacity(opacity);
      return true;
    }

    const MARGINS full_glass = {-1, -1, -1, -1};
    DwmExtendFrameIntoClientArea(window, &full_glass);

    bool ok = false;
    if (mode == "transparent") {
      DwmSetWindowAttribute(window, DWMWA_SYSTEMBACKDROP_TYPE, &kBackdropNone,
                            sizeof(kBackdropNone));
      ok = SetAccentPolicy(window, kAccentTransparentGradient, 2, abgr);
    } else {
      // Clear legacy accent policy so Windows 11 system backdrop renders cleanly
      // without drag lag.
      SetAccentPolicy(window, kAccentDisabled, 0, 0);

      if (mode == "mica") {
        const HRESULT hr = DwmSetWindowAttribute(
            window, DWMWA_SYSTEMBACKDROP_TYPE, &kBackdropMainWindow,
            sizeof(kBackdropMainWindow));
        ok = SUCCEEDED(hr) ||
             SetAccentPolicy(window, kAccentBlurBehind, 2, acrylic_abgr);
      } else if (mode == "blur") {
        const HRESULT hr = DwmSetWindowAttribute(
            window, DWMWA_SYSTEMBACKDROP_TYPE, &kBackdropTransientWindow,
            sizeof(kBackdropTransientWindow));
        ok = SUCCEEDED(hr) ||
             SetAccentPolicy(window, kAccentBlurBehind, 2, acrylic_abgr);
      } else {
        // "acrylic" or "liquidGlass": native Windows 11 Acrylic Gaussian blur,
        // falling back to Windows 10 SetWindowCompositionAttribute Acrylic.
        const HRESULT hr = DwmSetWindowAttribute(
            window, DWMWA_SYSTEMBACKDROP_TYPE, &kBackdropTransientWindow,
            sizeof(kBackdropTransientWindow));
        ok = SUCCEEDED(hr) ||
             SetAccentPolicy(window, kAccentAcrylicBlurBehind, 2, acrylic_abgr);
      }
    }
    SetWindowOpacity(opacity);
    return ok;
  }

  void SetClickThrough(bool enabled) {
    const HWND window = GetRootWindow();
    LONG_PTR style = GetWindowLongPtr(window, GWL_EXSTYLE);
    if (enabled) {
      style |= WS_EX_TRANSPARENT | WS_EX_NOACTIVATE;
    } else {
      style &= ~(WS_EX_TRANSPARENT | WS_EX_NOACTIVATE);
    }
    SetWindowLongPtr(window, GWL_EXSTYLE, style);
    SetWindowPos(window, nullptr, 0, 0, 0, 0,
                 SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE |
                     SWP_FRAMECHANGED);
  }

  void ShowInactiveAt(double x, double y, double scale) {
    SetWindowPos(GetRootWindow(), HWND_TOPMOST, static_cast<int>(x * scale),
                 static_cast<int>(y * scale), 0, 0,
                 SWP_NOSIZE | SWP_NOACTIVATE | SWP_SHOWWINDOW);
  }

 private:
  HWND GetRootWindow() const {
    return GetAncestor(registrar_->GetView()->GetNativeWindow(), GA_ROOT);
  }

  bool SetAccentPolicy(HWND hwnd, int state, int flags, uint32_t abgr) {
    struct AccentPolicy {
      int accent_state;
      int accent_flags;
      uint32_t gradient_color;
      int animation_id;
    };
    struct WindowCompositionAttribData {
      int attrib;
      PVOID data;
      SIZE_T size_of_data;
    };
    using SetWindowCompositionAttributeFn =
        BOOL(WINAPI*)(HWND, WindowCompositionAttribData*);

    const HMODULE user32 = GetModuleHandleW(L"user32.dll");
    if (!user32) return false;
    const auto set_attrib = reinterpret_cast<SetWindowCompositionAttributeFn>(
        GetProcAddress(user32, "SetWindowCompositionAttribute"));
    if (!set_attrib) return false;

    AccentPolicy policy = {state, flags, abgr, 0};
    WindowCompositionAttribData data = {19, &policy, sizeof(policy)};
    return set_attrib(hwnd, &data) != FALSE;
  }

  void HandleEffectsMethodCall(
      const flutter::MethodCall<flutter::EncodableValue>& call,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
    const auto* arguments =
        std::get_if<flutter::EncodableMap>(call.arguments());
    if (call.method_name() == "setWindowOpacity") {
      if (arguments == nullptr) {
        result->Error("invalid_arguments", "Expected an argument map");
        return;
      }
      double opacity = 1.0;
      if (const auto it = arguments->find(flutter::EncodableValue("opacity"));
          it != arguments->end() && std::holds_alternative<double>(it->second)) {
        opacity = std::get<double>(it->second);
      }
      result->Success(flutter::EncodableValue(SetWindowOpacity(opacity)));
      return;
    }
    if (call.method_name() != "setWindowBackdrop") {
      result->NotImplemented();
      return;
    }
    if (arguments == nullptr) {
      result->Error("invalid_arguments", "Expected an argument map");
      return;
    }
    std::string mode = "liquidGlass";
    if (const auto it = arguments->find(flutter::EncodableValue("mode"));
        it != arguments->end() && std::holds_alternative<std::string>(it->second)) {
      mode = std::get<std::string>(it->second);
    }
    uint32_t tint_argb = 0xCC161616;
    if (const auto it = arguments->find(flutter::EncodableValue("tintColor"));
        it != arguments->end()) {
      if (const auto* val64 = std::get_if<int64_t>(&it->second)) {
        tint_argb = static_cast<uint32_t>(*val64);
      } else if (const auto* val32 = std::get_if<int32_t>(&it->second)) {
        tint_argb = static_cast<uint32_t>(*val32);
      }
    }
    bool dark_mode = true;
    if (const auto it = arguments->find(flutter::EncodableValue("darkMode"));
        it != arguments->end() && std::holds_alternative<bool>(it->second)) {
      dark_mode = std::get<bool>(it->second);
    }
    bool rounded_corners = true;
    if (const auto it =
            arguments->find(flutter::EncodableValue("roundedCorners"));
        it != arguments->end() && std::holds_alternative<bool>(it->second)) {
      rounded_corners = std::get<bool>(it->second);
    }
    double opacity = 1.0;
    if (const auto it = arguments->find(flutter::EncodableValue("opacity"));
        it != arguments->end() && std::holds_alternative<double>(it->second)) {
      opacity = std::get<double>(it->second);
    }
    const bool ok =
        SetWindowBackdrop(mode, tint_argb, dark_mode, rounded_corners, opacity);
    result->Success(flutter::EncodableValue(ok));
  }

  void NotifyWindowState(bool active, bool interacting) {
    if (destroying_ || !backdrop_configured_) return;
    if (window_active_ == active && window_interacting_ == interacting) return;
    window_active_ = active;
    window_interacting_ = interacting;
    effects_channel_.InvokeMethod(
        "windowStateChanged",
        std::make_unique<flutter::EncodableValue>(flutter::EncodableMap{
            {flutter::EncodableValue("active"), flutter::EncodableValue(active)},
            {flutter::EncodableValue("interacting"),
             flutter::EncodableValue(interacting)},
        }));
  }

  std::optional<LRESULT> HandleWindowMessage(HWND hwnd, UINT message,
                                             WPARAM wparam, LPARAM lparam) {
    if (hwnd != GetRootWindow()) return std::nullopt;
    const bool preview =
        (GetWindowLongPtr(hwnd, GWL_EXSTYLE) & WS_EX_NOACTIVATE) != 0;
    switch (message) {
      case WM_DESTROY:
      case WM_NCDESTROY:
        destroying_ = true;
        break;
      case WM_DWMCOMPOSITIONCHANGED:
        if (translucent_backdrop_) {
          const MARGINS full_glass = {-1, -1, -1, -1};
          DwmExtendFrameIntoClientArea(hwnd, &full_glass);
        }
        break;
      case WM_ENTERSIZEMOVE:
        if (!preview && IsWindowVisible(hwnd)) {
          NotifyWindowState(window_active_, true);
        }
        break;
      case WM_EXITSIZEMOVE:
        if (!preview && IsWindowVisible(hwnd)) {
          NotifyWindowState(window_active_, false);
        }
        break;
      case WM_WINDOWPOSCHANGING: {
        auto* position = reinterpret_cast<WINDOWPOS*>(lparam);
        if (preview ||
            (!IsWindowVisible(hwnd) && !(position->flags & SWP_SHOWWINDOW))) {
          position->flags |= SWP_NOACTIVATE;
        }
        break;
      }
      case WM_ACTIVATE: {
        const bool active = LOWORD(wparam) != WA_INACTIVE;
        // desktop_multi_window otherwise focuses even deactivated or hidden
        // windows. Both previews and idle detached windows must remain inert.
        if (!active || preview || !IsWindowVisible(hwnd)) {
          return 0;
        }
        break;
      }
      case WM_SETFOCUS:
        if (!preview && IsWindowVisible(hwnd) &&
            GetForegroundWindow() == hwnd) {
          SetFocus(registrar_->GetView()->GetNativeWindow());
          return 0;
        }
        break;
    }
    return std::nullopt;
  }

  void RestoreForegroundFocusAfterCreation() {
    // desktop_multi_window focuses its child view before registering plugins,
    // even for hidden windows. Restore the foreground Flutter view on this
    // thread without activating another application.
    const HWND view = registrar_->GetView()->GetNativeWindow();
    const HWND window = GetRootWindow();
    const HWND foreground = GetForegroundWindow();
    if (!IsWindowVisible(window) && GetFocus() == view &&
        foreground != nullptr && foreground != window &&
        GetWindowThreadProcessId(foreground, nullptr) == GetCurrentThreadId()) {
      const HWND foreground_view =
          FindWindowEx(foreground, nullptr, L"FLUTTERVIEW", nullptr);
      if (foreground_view != nullptr) SetFocus(foreground_view);
    }
  }

  flutter::PluginRegistrarWindows* registrar_;
  PlotTrackpad trackpad_;
  flutter::MethodChannel<flutter::EncodableValue> effects_channel_;
  int window_proc_id_ = -1;
  bool window_active_ = true;
  bool window_interacting_ = false;
  bool backdrop_configured_ = false;
  bool translucent_backdrop_ = false;
  bool destroying_ = false;
};

}  // namespace

void TalDragPreviewPluginRegisterWithRegistrar(
    FlutterDesktopPluginRegistrarRef registrar_ref) {
  auto* registrar =
      flutter::PluginRegistrarManager::GetInstance()
          ->GetRegistrar<flutter::PluginRegistrarWindows>(registrar_ref);
  auto plugin = std::make_unique<TalDragPreviewPlugin>(registrar);
  auto channel =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          registrar->messenger(), "take_a_look/drag_preview_window",
          &flutter::StandardMethodCodec::GetInstance());
  auto* plugin_ptr = plugin.get();
  channel->SetMethodCallHandler([plugin_ptr](const auto& call, auto result) {
    if (call.method_name() != "setClickThrough" &&
        call.method_name() != "showInactiveAt") {
      result->NotImplemented();
      return;
    }
    const auto* arguments =
        std::get_if<flutter::EncodableMap>(call.arguments());
    if (arguments == nullptr) {
      result->Error("invalid_arguments", "Expected an argument map");
      return;
    }
    if (call.method_name() == "showInactiveAt") {
      const auto x = arguments->find(flutter::EncodableValue("x"));
      const auto y = arguments->find(flutter::EncodableValue("y"));
      const auto scale =
          arguments->find(flutter::EncodableValue("devicePixelRatio"));
      if (x == arguments->end() || y == arguments->end() ||
          scale == arguments->end() ||
          !std::holds_alternative<double>(x->second) ||
          !std::holds_alternative<double>(y->second) ||
          !std::holds_alternative<double>(scale->second) ||
          std::get<double>(scale->second) <= 0) {
        result->Error("invalid_arguments", "Expected coordinates and scale");
        return;
      }
      plugin_ptr->ShowInactiveAt(std::get<double>(x->second),
                                 std::get<double>(y->second),
                                 std::get<double>(scale->second));
      result->Success();
      return;
    }
    const auto iterator = arguments->find(flutter::EncodableValue("enabled"));
    if (iterator == arguments->end() ||
        !std::holds_alternative<bool>(iterator->second)) {
      result->Error("invalid_arguments", "Expected enabled boolean");
      return;
    }
    plugin_ptr->SetClickThrough(std::get<bool>(iterator->second));
    result->Success();
  });
  registrar->AddPlugin(std::move(plugin));
}
