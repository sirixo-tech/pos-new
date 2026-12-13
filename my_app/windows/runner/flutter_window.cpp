#include "flutter_window.h"
#include "scanner_status.h"

#include <optional>
#include <vector>
#include <string>
#include <stdexcept>
#include <thread>
#include <flutter/standard_method_codec.h>

namespace {

constexpr UINT kPlatformTaskMessage = WM_USER + 102;

// Windows 10 TabTip and the Windows 11 touch keyboard. A key press activates
// that window, and Flutter then drops the text connection, so typed letters
// never reach the field.
bool IsTouchKeyboardWindow(HWND hwnd) {
  if (hwnd == nullptr) return false;

  wchar_t cls[256];
  if (GetClassName(hwnd, cls, 256) > 0) {
    if (wcsstr(cls, L"IPTip_Main_Window") != nullptr ||
        wcsstr(cls, L"TabTip") != nullptr) {
      return true;
    }
  }

  DWORD pid = 0;
  GetWindowThreadProcessId(hwnd, &pid);
  if (pid == 0) return false;
  HANDLE process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid);
  if (process == nullptr) return false;

  wchar_t path[MAX_PATH];
  DWORD size = MAX_PATH;
  bool match = false;
  if (QueryFullProcessImageName(process, 0, path, &size)) {
    const wchar_t* file = path;
    for (const wchar_t* p = path; *p != L'\0'; ++p) {
      if (*p == L'\\' || *p == L'/') file = p + 1;
    }
    match = _wcsicmp(file, L"TabTip.exe") == 0 ||
            _wcsicmp(file, L"TextInputHost.exe") == 0;
  }
  CloseHandle(process);
  return match;
}

}  // namespace

#include "flutter/generated_plugin_registrant.h"

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project) {}

FlutterWindow::~FlutterWindow() {}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  RECT frame = GetClientArea();

  // The size here must match the window dimensions to avoid unnecessary surface
  // creation / destruction in the startup path.
  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
      frame.right - frame.left, frame.bottom - frame.top, project_);
  // Ensure that basic setup of the controller was successful.
  if (!flutter_controller_->engine() || !flutter_controller_->view()) {
    return false;
  }
  RegisterPlugins(flutter_controller_->engine());
  platform_tasks_ = std::make_shared<PlatformTaskQueue>();
  platform_tasks_->hwnd = GetHandle();
  scanner_in_flight_ = std::make_shared<std::atomic<bool>>(false);

  auto tasks = platform_tasks_;
  auto post_to_platform = [tasks](std::function<void()> fn) {
    HWND target = nullptr;
    {
      std::lock_guard<std::mutex> lock(tasks->mutex);
      if (!tasks->alive || tasks->hwnd == nullptr) return;
      tasks->tasks.push_back(std::move(fn));
      target = tasks->hwnd;
    }
    ::PostMessageW(target, kPlatformTaskMessage, 0, 0);
  };

  windows_printer_ = std::make_unique<WindowsPrinter>(
      flutter_controller_->engine()->messenger(), post_to_platform);
  windows_scale_ = std::make_unique<WindowsScale>(
      flutter_controller_->engine()->messenger());
  touch_keyboard_ = std::make_unique<TouchKeyboard>(
      flutter_controller_->engine()->messenger(), GetHandle());
  scanner_status_ = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
      flutter_controller_->engine()->messenger(), "pos_main/scanner_status",
      &flutter::StandardMethodCodec::GetInstance());
  auto in_flight = scanner_in_flight_;
  scanner_status_->SetMethodCallHandler(
      [post_to_platform, in_flight](const auto& call, auto raw_result) {
        if (call.method_name() != "getStatus") {
          raw_result->NotImplemented();
          return;
        }
        bool expected = false;
        if (!in_flight->compare_exchange_strong(expected, true)) {
          raw_result->Error("SCANNER_BUSY", "Scanner check already in progress.");
          return;
        }
        std::shared_ptr<flutter::MethodResult<flutter::EncodableValue>> result(
            raw_result.release());
        std::thread([post_to_platform, in_flight, result]() {
          try {
            auto status = ScannerStatus();
            in_flight->store(false);
            post_to_platform([result, status = std::move(status)]() {
              result->Success(flutter::EncodableValue(status));
            });
          } catch (const std::exception& error) {
            std::string message = error.what();
            in_flight->store(false);
            post_to_platform([result, message = std::move(message)]() {
              result->Error("SCANNER_STATUS", message);
            });
          }
        }).detach();
      });
  menu_speech_ = std::make_unique<MenuSpeech>(flutter_controller_->engine()->messenger(), GetHandle());
  SetChildContent(flutter_controller_->view()->GetNativeWindow());

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    this->Show();
  });

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::DrainPlatformTasks() {
  if (!platform_tasks_) return;
  std::deque<std::function<void()>> batch;
  {
    std::lock_guard<std::mutex> lock(platform_tasks_->mutex);
    if (!platform_tasks_->alive) return;
    batch.swap(platform_tasks_->tasks);
  }
  for (auto& fn : batch) {
    fn();
  }
}

void FlutterWindow::RecoverFlutterSurface(HWND hwnd) {
  if (::IsIconic(hwnd)) return;
  if (flutter_controller_) {
    auto* view = flutter_controller_->view();
    if (view != nullptr && view->GetNativeWindow() != nullptr) {
      RECT frame = GetClientArea();
      if (frame.right > frame.left && frame.bottom > frame.top) {
        ::MoveWindow(view->GetNativeWindow(), frame.left, frame.top,
                     frame.right - frame.left, frame.bottom - frame.top,
                     TRUE);
      }
    }
    flutter_controller_->ForceRedraw();
  }
  ::InvalidateRect(hwnd, nullptr, TRUE);
}

void FlutterWindow::OnDestroy() {
  if (platform_tasks_) {
    std::lock_guard<std::mutex> lock(platform_tasks_->mutex);
    platform_tasks_->alive = false;
    platform_tasks_->hwnd = nullptr;
    platform_tasks_->tasks.clear();
  }
  windows_printer_.reset();
  windows_scale_.reset();
  touch_keyboard_.reset();
  scanner_status_.reset();
  menu_speech_.reset();
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  if (message == kPlatformTaskMessage) {
    DrainPlatformTasks();
    return 0;
  }
  if (menu_speech_ && menu_speech_->HandleMessage(message, wparam)) return 0;
  if (message == WM_TIMER && wparam == TouchKeyboard::kTimerId &&
      touch_keyboard_) {
    touch_keyboard_->OnTimer();
    return 0;
  }

  // Keep the Flutter view focused while the touch keyboard is up. Swallowing
  // this deactivation stops the engine from closing the text field.
  if (message == WM_ACTIVATE && LOWORD(wparam) == WA_INACTIVE &&
      flutter_controller_) {
    HWND next = reinterpret_cast<HWND>(lparam);
    if (IsTouchKeyboardWindow(next)) {
      auto* view = flutter_controller_->view();
      if (view != nullptr) {
        HWND native = view->GetNativeWindow();
        if (native != nullptr) SetFocus(native);
      }
      return 0;
    }
  }

  // Give Flutter, including plugins, an opportunity to handle window messages.
  if (flutter_controller_) {
    std::optional<LRESULT> result =
        flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                      lparam);
    if (result) {
      return *result;
    }
  }

  switch (message) {
    case WM_FONTCHANGE:
      flutter_controller_->engine()->ReloadSystemFonts();
      break;
    case WM_SIZE:
      if (wparam == SIZE_MINIMIZED) {
        is_minimized_ = true;
      } else if (is_minimized_ &&
                 (wparam == SIZE_RESTORED || wparam == SIZE_MAXIMIZED)) {
        is_minimized_ = false;
        RecoverFlutterSurface(hwnd);
      }
      break;
    case WM_POWERBROADCAST:
      if (wparam == PBT_APMRESUMEAUTOMATIC ||
          wparam == PBT_APMRESUMESUSPEND ||
          wparam == PBT_POWERSETTINGCHANGE) {
        RecoverFlutterSurface(hwnd);
      }
      break;
    case WM_DISPLAYCHANGE:
    case WM_USER + 101:
      RecoverFlutterSurface(hwnd);
      break;
    case WM_ACTIVATE:
      if (LOWORD(wparam) != WA_INACTIVE && flutter_controller_) {
        RecoverFlutterSurface(hwnd);
      }
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
