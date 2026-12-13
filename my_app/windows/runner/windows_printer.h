#pragma once

#include <flutter/method_channel.h>
#include <flutter/encodable_value.h>
#include <functional>
#include <memory>

class WindowsPrinter {
 public:
  using PlatformTaskPoster = std::function<void(std::function<void()>)>;

  explicit WindowsPrinter(flutter::BinaryMessenger* messenger,
                          PlatformTaskPoster post_to_platform = nullptr);
  ~WindowsPrinter();

 private:
  struct WorkerState;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> channel_;
  std::shared_ptr<WorkerState> worker_;
};
