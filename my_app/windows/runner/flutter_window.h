#ifndef RUNNER_FLUTTER_WINDOW_H_
#define RUNNER_FLUTTER_WINDOW_H_

#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <flutter/method_channel.h>
#include <flutter/encodable_value.h>

#include <atomic>
#include <deque>
#include <functional>
#include <memory>
#include <mutex>

#include "win32_window.h"
#include "menu_speech.h"
#include "touch_keyboard.h"
#include "windows_printer.h"
#include "windows_scale.h"

// A window that does nothing but host a Flutter view.
class FlutterWindow : public Win32Window {
 public:
  // Creates a new FlutterWindow hosting a Flutter view running |project|.
  explicit FlutterWindow(const flutter::DartProject& project);
  virtual ~FlutterWindow();

 protected:
  // Win32Window:
  bool OnCreate() override;
  void OnDestroy() override;
  LRESULT MessageHandler(HWND window, UINT const message, WPARAM const wparam,
                         LPARAM const lparam) noexcept override;

 private:
  struct PlatformTaskQueue {
    std::mutex mutex;
    std::deque<std::function<void()>> tasks;
    HWND hwnd = nullptr;
    bool alive = true;
  };

  void DrainPlatformTasks();
  void RecoverFlutterSurface(HWND hwnd);

  // The project to run.
  flutter::DartProject project_;

  // The Flutter instance hosted by this window.
  std::unique_ptr<flutter::FlutterViewController> flutter_controller_;
  std::unique_ptr<MenuSpeech> menu_speech_;
  std::unique_ptr<WindowsPrinter> windows_printer_;
  std::unique_ptr<WindowsScale> windows_scale_;
  std::unique_ptr<TouchKeyboard> touch_keyboard_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> scanner_status_;
  std::shared_ptr<PlatformTaskQueue> platform_tasks_;
  std::shared_ptr<std::atomic<bool>> scanner_in_flight_;
  bool is_minimized_ = false;
};

#endif  // RUNNER_FLUTTER_WINDOW_H_
