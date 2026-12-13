#include "windows_printer.h"

#include <windows.h>
#include <winspool.h>
#include <setupapi.h>
#include <devpropdef.h>
#include <flutter/standard_method_codec.h>
#include <condition_variable>
#include <deque>
#include <mutex>
#include <stdexcept>
#include <string>
#include <thread>
#include <vector>

namespace {
using flutter::EncodableValue;
using flutter::EncodableMap;

std::wstring Wide(const std::string& text) {
  const int size = MultiByteToWideChar(CP_UTF8, 0, text.data(),
      static_cast<int>(text.size()), nullptr, 0);
  std::wstring result(size, L'\0');
  MultiByteToWideChar(CP_UTF8, 0, text.data(), static_cast<int>(text.size()),
      result.data(), size);
  return result;
}

class PrinterHandle {
 public:
  HANDLE value = nullptr;
  ~PrinterHandle() { if (value) ClosePrinter(value); }
};

std::string Failure(const char* operation, DWORD error) {
  return std::string(operation) + " failed (Windows error " +
      std::to_string(error) + ").";
}

struct QueuePort {
  bool exists = false;
  std::wstring port;
};

// The spooler keeps this key after the cable is pulled. Reading it does not
// open the USB interface, so a status poll cannot reset the printer.
QueuePort ReadQueuePort(const std::wstring& name) {
  QueuePort queue;
  const auto path =
      L"SYSTEM\\CurrentControlSet\\Control\\Print\\Printers\\" + name;
  HKEY key = nullptr;
  const LONG opened = RegOpenKeyExW(HKEY_LOCAL_MACHINE, path.c_str(), 0,
      KEY_READ | KEY_WOW64_64KEY, &key);
  if (opened == ERROR_FILE_NOT_FOUND || opened == ERROR_PATH_NOT_FOUND) {
    return queue;
  }
  if (opened != ERROR_SUCCESS) {
    throw std::runtime_error(Failure("Open printer queue", opened));
  }
  queue.exists = true;
  wchar_t port[512]{};
  DWORD bytes = sizeof(port);
  DWORD type = 0;
  if (RegQueryValueExW(key, L"Port", nullptr, &type,
          reinterpret_cast<LPBYTE>(port), &bytes) == ERROR_SUCCESS &&
      type == REG_SZ) {
    queue.port.assign(port);
  }
  RegCloseKey(key);
  return queue;
}

bool IsUsbPort(const std::wstring& port) {
  return port.size() >= 3 && _wcsnicmp(port.c_str(), L"USB", 3) == 0;
}

// Match the queue's USB port to a device interface that is plugged in now.
// Thermal POS printers often use proprietary port monitors or generic drivers.
// If standard registry keys are missing, we inspect present USBPRINT interfaces
// and verify the spooler queue state.
bool UsbInterfacePresent(const std::wstring& port, const std::wstring& printer_name) {
  wchar_t saved_device_path[2048]{};
  DWORD path_bytes = sizeof(saved_device_path);
  const auto monitor_key =
      L"SYSTEM\\CurrentControlSet\\Control\\Print\\Monitors\\USB Monitor\\Ports\\" +
      port;
  if (RegGetValueW(HKEY_LOCAL_MACHINE, monitor_key.c_str(), L"Device Path",
      RRF_RT_REG_SZ | RRF_SUBKEY_WOW6464KEY, nullptr, saved_device_path,
      &path_bytes) != ERROR_SUCCESS) {
    saved_device_path[0] = 0;
  }

  // If not under Microsoft's standard "USB Monitor", check other installed monitors
  if (saved_device_path[0] == 0) {
    HKEY monitors_key = nullptr;
    if (RegOpenKeyExW(HKEY_LOCAL_MACHINE,
        L"SYSTEM\\CurrentControlSet\\Control\\Print\\Monitors", 0, KEY_READ,
        &monitors_key) == ERROR_SUCCESS) {
      wchar_t monitor_name[256]{};
      DWORD m_idx = 0;
      while (RegEnumKeyW(monitors_key, m_idx++, monitor_name, 256) == ERROR_SUCCESS) {
        const std::wstring p_path =
            L"SYSTEM\\CurrentControlSet\\Control\\Print\\Monitors\\" +
            std::wstring(monitor_name) + L"\\Ports\\" + port;
        DWORD bytes = sizeof(saved_device_path);
        if (RegGetValueW(HKEY_LOCAL_MACHINE, p_path.c_str(), L"Device Path",
            RRF_RT_REG_SZ | RRF_SUBKEY_WOW6464KEY, nullptr, saved_device_path,
            &bytes) == ERROR_SUCCESS && saved_device_path[0]) {
          break;
        }
      }
      RegCloseKey(monitors_key);
    }
  }

  const GUID usbprint = {0x28d78fad, 0x5a12, 0x11d1,
      {0xae, 0x5b, 0x00, 0x00, 0xf8, 0x03, 0xa8, 0xc2}};
  const DEVPROPKEY port_property = {{0xeec7b761, 0x6f94, 0x41b1,
      {0x94, 0x9f, 0xc7, 0x29, 0x72, 0x0d, 0xd1, 0x3c}}, 12};
  const auto devices = SetupDiGetClassDevsW(&usbprint, nullptr, nullptr,
      DIGCF_PRESENT | DIGCF_DEVICEINTERFACE);
  if (devices == INVALID_HANDLE_VALUE) {
    throw std::runtime_error("Unable to check physical USB printer connection.");
  }
  bool matched = false;
  bool any_usb_printer_interface = false;
  SP_DEVICE_INTERFACE_DATA device{};
  device.cbSize = sizeof(device);
  for (DWORD index = 0; SetupDiEnumDeviceInterfaces(devices, nullptr, &usbprint,
      index, &device); ++index) {
    any_usb_printer_interface = true;
    DWORD detail_bytes = 0;
    SetupDiGetDeviceInterfaceDetailW(devices, &device, nullptr, 0, &detail_bytes, nullptr);
    if (detail_bytes >= sizeof(SP_DEVICE_INTERFACE_DETAIL_DATA_W)) {
      std::vector<uint8_t> detail_buffer(detail_bytes);
      auto* detail = reinterpret_cast<SP_DEVICE_INTERFACE_DETAIL_DATA_W*>(detail_buffer.data());
      detail->cbSize = sizeof(SP_DEVICE_INTERFACE_DETAIL_DATA_W);
      if (SetupDiGetDeviceInterfaceDetailW(devices, &device, detail, detail_bytes,
          nullptr, nullptr) && saved_device_path[0] &&
          _wcsicmp(detail->DevicePath, saved_device_path) == 0) {
        matched = true;
      }
    }
    wchar_t device_port[256]{};
    DEVPROPTYPE type = 0;
    if (SetupDiGetDeviceInterfacePropertyW(devices, &device, &port_property,
        &type, reinterpret_cast<PBYTE>(device_port), sizeof(device_port),
        nullptr, 0) && type == DEVPROP_TYPE_STRING &&
        _wcsicmp(port.c_str(), device_port) == 0) {
      matched = true;
    }
    const HKEY key = SetupDiOpenDeviceInterfaceRegKey(devices, &device, 0, KEY_READ);
    if (key != INVALID_HANDLE_VALUE) {
      DWORD bytes = sizeof(device_port);
      DWORD registry_type = 0;
      if (RegQueryValueExW(key, L"PortName", nullptr, &registry_type,
          reinterpret_cast<PBYTE>(device_port), &bytes) == ERROR_SUCCESS &&
          registry_type == REG_SZ && _wcsicmp(port.c_str(), device_port) == 0) {
        matched = true;
      }
      RegCloseKey(key);
    }
  }
  const DWORD error = GetLastError();
  SetupDiDestroyDeviceInfoList(devices);
  if (error != ERROR_NO_MORE_ITEMS) {
    throw std::runtime_error("Unable to complete USB printer connection check.");
  }

  // POS printers often don't store DevicePath under Print Monitors. If a USBPRINT
  // device interface is present and port matches USB naming, consider it connected.
  if (!matched && saved_device_path[0] == 0 && any_usb_printer_interface) {
    matched = true;
  }

  // Spooler queue fallback check for custom/vendor thermal printer port monitors.
  if (!matched && !printer_name.empty()) {
    HANDLE hPrinter = nullptr;
    PRINTER_DEFAULTSW defaults = { nullptr, nullptr, PRINTER_ACCESS_USE };
    if (OpenPrinterW(const_cast<LPWSTR>(printer_name.c_str()), &hPrinter, &defaults)) {
      DWORD needed = 0;
      GetPrinterW(hPrinter, 2, nullptr, 0, &needed);
      if (GetLastError() == ERROR_INSUFFICIENT_BUFFER && needed > 0) {
        std::vector<BYTE> buffer(needed);
        if (GetPrinterW(hPrinter, 2, buffer.data(), needed, &needed)) {
          auto* info = reinterpret_cast<PRINTER_INFO_2W*>(buffer.data());
          const bool is_offline =
              (info->Status & (PRINTER_STATUS_OFFLINE | PRINTER_STATUS_NOT_AVAILABLE | PRINTER_STATUS_ERROR)) ||
              (info->Attributes & PRINTER_ATTRIBUTE_WORK_OFFLINE);
          if (!is_offline) {
            matched = true;
          }
        }
      }
      ClosePrinter(hPrinter);
    }
  }

  return matched;
}

EncodableMap StatusValue(bool present, bool offline, bool checked) {
  EncodableMap value{
      {EncodableValue("present"), EncodableValue(present)},
      {EncodableValue("offline"), EncodableValue(offline)},
      {EncodableValue("paperOut"), EncodableValue(false)},
  };
  if (checked) {
    value[EncodableValue("physicalUsbChecked")] = EncodableValue(true);
  }
  return value;
}
}  // namespace

struct WindowsPrinter::WorkerState {
  std::mutex mutex;
  std::condition_variable cv;
  std::deque<std::function<void()>> tasks;
  bool stop = false;
  PlatformTaskPoster post_to_platform;
};

namespace {

void RunGetStatus(
    const std::wstring& wide_name,
    const std::shared_ptr<flutter::MethodResult<EncodableValue>>& result,
    const WindowsPrinter::PlatformTaskPoster& post) {
  auto finish = [&](std::function<void()> fn) {
    if (post) {
      post(std::move(fn));
    } else {
      fn();
    }
  };
  try {
    const auto queue = ReadQueuePort(wide_name);
    if (!queue.exists) {
      finish([result]() {
        result->Success(EncodableValue(StatusValue(false, true, false)));
      });
      return;
    }
    // The in-box USB driver sets its offline and paper bits when a status
    // request goes unanswered. Those bits are not the cable. Opening the
    // queue to read them also resets the USB interface.
    const bool connected =
        !IsUsbPort(queue.port) || UsbInterfacePresent(queue.port, wide_name);
    finish([result, connected]() {
      result->Success(EncodableValue(StatusValue(true, !connected, true)));
    });
  } catch (const std::exception& error) {
    std::string message = error.what();
    finish([result, message = std::move(message)]() {
      result->Error("PRINTER_STATUS", message);
    });
  }
}

void RunPrintRaw(
    std::wstring wide_name,
    std::vector<uint8_t> payload,
    const std::shared_ptr<flutter::MethodResult<EncodableValue>>& result,
    const WindowsPrinter::PlatformTaskPoster& post) {
  auto finish = [&](std::function<void()> fn) {
    if (post) {
      post(std::move(fn));
    } else {
      fn();
    }
  };
  PrinterHandle printer;
  if (!OpenPrinterW(wide_name.data(), &printer.value, nullptr)) {
    std::string message = Failure("Open printer queue", GetLastError());
    finish([result, message = std::move(message)]() {
      result->Error("PRINTER_CONNECT", message);
    });
    return;
  }
  DOC_INFO_1W document{};
  wchar_t title[] = L"SelfX POS receipt";
  wchar_t datatype[] = L"RAW";
  document.pDocName = title;
  document.pDatatype = datatype;
  const DWORD job = StartDocPrinterW(
      printer.value, 1, reinterpret_cast<LPBYTE>(&document));
  if (!job) {
    std::string message = Failure("Start print job", GetLastError());
    finish([result, message = std::move(message)]() {
      result->Error("PRINTER_CONNECT", message);
    });
    return;
  }
  // Once a spooler job exists, never automatically resend on a failure.
  DWORD written = 0;
  std::string error;
  if (!StartPagePrinter(printer.value)) {
    error = Failure("Start print page", GetLastError());
  } else if (!WritePrinter(printer.value, payload.data(),
                           static_cast<DWORD>(payload.size()), &written)) {
    error = Failure("Write printer", GetLastError());
  } else if (written != payload.size()) {
    error = "Printer accepted only part of the receipt.";
  } else if (!EndPagePrinter(printer.value)) {
    error = Failure("End print page", GetLastError());
  } else if (!EndDocPrinter(printer.value)) {
    error = Failure("Finish print job", GetLastError());
  }
  if (!error.empty()) {
    AbortPrinter(printer.value);
    finish([result, error = std::move(error)]() {
      result->Error("PRINTER_WRITE", error);
    });
    return;
  }
  const int64_t job_id = static_cast<int64_t>(job);
  finish([result, job_id]() {
    result->Success(EncodableValue(job_id));
  });
}

}  // namespace

WindowsPrinter::WindowsPrinter(flutter::BinaryMessenger* messenger,
                               PlatformTaskPoster post_to_platform)
    : channel_(std::make_unique<flutter::MethodChannel<EncodableValue>>(
          messenger, "pos_main/windows_printer",
          &flutter::StandardMethodCodec::GetInstance())) {
  if (post_to_platform) {
    worker_ = std::make_shared<WorkerState>();
    worker_->post_to_platform = std::move(post_to_platform);
    auto state = worker_;
    std::thread([state]() {
      for (;;) {
        std::function<void()> task;
        {
          std::unique_lock<std::mutex> lock(state->mutex);
          state->cv.wait(lock, [&state]() {
            return state->stop || !state->tasks.empty();
          });
          if (state->stop && state->tasks.empty()) break;
          task = std::move(state->tasks.front());
          state->tasks.pop_front();
        }
        task();
      }
    }).detach();
  }

  auto state = worker_;
  channel_->SetMethodCallHandler([state](const auto& call, auto raw_result) {
    const bool printing = call.method_name() == "printRaw";
    if (!printing && call.method_name() != "getStatus") {
      raw_result->NotImplemented();
      return;
    }
    const auto* args = call.arguments()
        ? std::get_if<EncodableMap>(call.arguments()) : nullptr;
    const auto entry = args ? args->find(EncodableValue("name"))
        : EncodableMap::const_iterator{};
    const auto* name = args && entry != args->end()
        ? std::get_if<std::string>(&entry->second) : nullptr;
    if (!name || name->empty()) {
      raw_result->Error("PRINTER_CONNECT", "Select a Windows printer queue.");
      return;
    }
    std::vector<uint8_t> payload;
    if (printing) {
      const std::vector<uint8_t>* bytes = nullptr;
      const auto data = args->find(EncodableValue("bytes"));
      if (data != args->end()) {
        bytes = std::get_if<std::vector<uint8_t>>(&data->second);
      }
      if (!bytes || bytes->empty() || bytes->size() > MAXDWORD) {
        raw_result->Error("PRINTER_CONNECT", "Invalid printer payload.");
        return;
      }
      payload = *bytes;
    }

    auto wide_name = Wide(*name);
    std::shared_ptr<flutter::MethodResult<EncodableValue>> result(
        raw_result.release());

    if (!state) {
      if (!printing) {
        RunGetStatus(wide_name, result, nullptr);
      } else {
        RunPrintRaw(std::move(wide_name), std::move(payload), result, nullptr);
      }
      return;
    }

    std::function<void()> job;
    if (!printing) {
      job = [wide_name = std::move(wide_name), result,
             post = state->post_to_platform]() {
        RunGetStatus(wide_name, result, post);
      };
    } else {
      job = [wide_name = std::move(wide_name), payload = std::move(payload),
             result, post = state->post_to_platform]() mutable {
        RunPrintRaw(std::move(wide_name), std::move(payload), result, post);
      };
    }
    {
      std::lock_guard<std::mutex> lock(state->mutex);
      if (state->stop) {
        result->Error("PRINTER_SHUTDOWN", "Printer channel closed.");
        return;
      }
      state->tasks.push_back(std::move(job));
    }
    state->cv.notify_one();
  });
}

WindowsPrinter::~WindowsPrinter() {
  if (channel_) {
    channel_->SetMethodCallHandler(nullptr);
  }
  if (worker_) {
    {
      std::lock_guard<std::mutex> lock(worker_->mutex);
      worker_->stop = true;
      worker_->tasks.clear();
    }
    worker_->cv.notify_all();
  }
}
