import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_thermal_printer/flutter_thermal_printer.dart';
import 'package:flutter_thermal_printer/printer_manager.dart';
import 'package:flutter_thermal_printer/utils/printer.dart';
import 'package:http/http.dart' as http;

import '../../models/pos_models.dart';
import '../../utils/thermal_printer_platform.dart';
import '../offline/pending_order.dart';
import '../pos_api.dart';
import '../pos_report_period.dart';
import 'esc_pos_builder.dart';
import 'bluetooth_print_transport.dart';
import 'bluetooth_paper_sensor.dart';
import 'macos_usb_discovery.dart';
import 'network_printer.dart';
import 'offline_receipt_builder.dart';
import 'offline_kot_builder.dart';
import 'printer_paper_sensor.dart';
import 'print_object_executor.dart';
import 'report_slip_layout.dart';
import 'print_skipped.dart';
import 'printer_health.dart';
import 'receipt_typography.dart';
import 'thermal_text_encoder.dart';
import 'usb_printer_config.dart';
import 'windows_printer_queue.dart';

/// Native Android / macOS / Windows / iOS — ESC/POS via USB, CUPS, Bluetooth, or LAN.
class PosReceiptPrinter {
  PosReceiptPrinter._();

  static final FlutterThermalPrinter _thermal = FlutterThermalPrinter.instance;
  static const _thermalChannel = MethodChannel('flutter_thermal_printer');
  static const _smartPosChannel = MethodChannel('pos_main/smartpos_printer');
  static const _bluetoothChannel = MethodChannel('pos_main/bluetooth');

  static bool get isSupported => true;

  static Future<Map<String, dynamic>> builtInDeviceInfo() async {
    if (!Platform.isAndroid) return const {};
    try {
      return await _smartPosChannel.invokeMapMethod<String, dynamic>(
            'getPrinterDeviceInfo',
          ) ??
          const {};
    } on MissingPluginException {
      return const {};
    } on PlatformException {
      return const {};
    }
  }

  /// iMin heads that are 58mm cannot print an 80mm rule. Load that once
  /// before any slip is built.
  static Future<void> _prepareBuiltInPaper() async {
    if (!Platform.isAndroid) {
      ReceiptTypography.headWidth = null;
      return;
    }
    final info = await builtInDeviceInfo();
    final paper = info['paper']?.toString().trim().toLowerCase();
    ReceiptTypography.headWidth = paper == '58mm' || paper == '56mm'
        ? '56mm'
        : null;
  }

  static String get unsupportedMessage => thermalPrinterUnsupportedMessage();

  /// Open USB/BLE transport ahead of the first ticket so checkout is not delayed.
  static Future<void> warmUp() async {
    try {
      await _prepareBuiltInPaper();
      final config = await UsbPrinterStorage.load();
      if (config == null) return;
      if (config.connection == PosPrinterConnection.bluetooth) {
        await _probeBluetooth(config, DateTime.now(), allowScan: true);
        return;
      }
      await probe();
      if (config.connection == PosPrinterConnection.network) {
        return;
      }
      if (config.connection == PosPrinterConnection.smartpos) {
        if (Platform.isAndroid) {
          await _smartPosChannel.invokeMethod<bool>('warmUpPrinter');
        }
        return;
      }
      final printer = await _resolveSavedPrinter();
      if (printer == null) return;
      await _ensureThermalConnected(printer);
    } catch (e) {
      debugPrint('[PRINT] warmUp skipped: $e');
    }
  }

  static bool get supportsBluetooth {
    if (Platform.isAndroid || Platform.isIOS || Platform.isMacOS) {
      return true;
    }
    // Windows BLE support exists in the plugin but is less reliable for ESC/POS.
    return Platform.isWindows;
  }

  static Future<List<UsbPrinterDevice>> listUsbPrinters() async {
    if (Platform.isMacOS) {
      final native = await MacosUsbDiscovery.listDevices();
      if (native.isNotEmpty) {
        return native;
      }
      return _listViaThermalPluginChannel();
    }

    final printers = await _fetchPrinters(ConnectionType.USB);
    return printers.map(_toDevice).toList();
  }

  static Future<List<UsbPrinterDevice>> _listViaThermalPluginChannel() async {
    try {
      final result = await _thermalChannel.invokeMethod<List<dynamic>>(
        'getUsbDevicesList',
      );
      if (result == null) {
        return [];
      }

      return result.map((entry) {
        final map = Map<String, dynamic>.from(entry as Map);
        final name = map['name']?.toString() ?? 'Printer';
        final productId = map['productId']?.toString() ?? '';
        final vendorId = map['vendorId']?.toString() ?? '';
        return UsbPrinterDevice(
          name: name,
          address: productId.isNotEmpty && productId != 'N/A'
              ? productId
              : vendorId,
          connection: PosPrinterConnection.usb,
          printable: true,
          source: 'cups',
        );
      }).toList();
    } catch (e, st) {
      debugPrint('Thermal plugin printer list failed: $e\n$st');
      return [];
    }
  }

  static Future<List<UsbPrinterDevice>> listBluetoothPrinters() async {
    if (!supportsBluetooth) return [];
    await ensureBluetoothPermissions();
    final printers = await _fetchPrinters(
      ConnectionType.BLE,
      timeout: const Duration(seconds: 12),
    );
    return printers.map(_toDevice).toList();
  }

  /// Prompt Android for Nearby devices / Bluetooth so BLE scan can start.
  static Future<void> ensureBluetoothPermissions() async {
    if (kIsWeb || !Platform.isAndroid) return;
    try {
      final granted = await _bluetoothChannel.invokeMethod<bool>(
        'ensurePermissions',
      );
      if (granted == true) return;
    } on MissingPluginException {
      return;
    } catch (e) {
      debugPrint('[PRINT] bluetooth permission request failed: $e');
      return;
    }
    throw StateError(
      'Bluetooth permission denied. Allow Nearby devices / Bluetooth, then Scan again.',
    );
  }

  static const _usbDevicesChannel = MethodChannel('pos_main/usb_devices');
  static const _usbDevicesEvents = EventChannel('pos_main/usb_devices_events');

  /// Android plug and unplug. Null off Android. Does not open the printer.
  static StreamSubscription<dynamic>? watchUsbHardware(
    void Function() onChange,
  ) {
    if (!Platform.isAndroid) return null;
    return _usbDevicesEvents.receiveBroadcastStream().listen(
      (_) => onChange(),
      onError: (Object _) {},
    );
  }

  /// Live Android USB devices. Null when the platform call is unavailable,
  /// so the existing list-based connection check still runs.
  static Future<List<Map<String, dynamic>>?> _androidAttachedUsb() async {
    try {
      final raw = await _usbDevicesChannel.invokeMethod<List<dynamic>>(
        'listAttached',
      );
      if (raw == null) return const [];
      return raw
          .whereType<Map>()
          .map((entry) => Map<String, dynamic>.from(entry))
          .toList();
    } on Object {
      return null;
    }
  }

  static bool _androidUsbStillAttached(
    UsbPrinterConfig config,
    List<Map<String, dynamic>> devices,
  ) {
    final address = config.address.trim().toLowerCase();
    final name = config.name.trim().toLowerCase();
    for (final device in devices) {
      final vendor = '${device['vendorId'] ?? ''}'.trim();
      final product = '${device['productId'] ?? ''}'.trim();
      if (vendor.isNotEmpty &&
          product.isNotEmpty &&
          address == '$vendor:$product'.toLowerCase()) {
        return true;
      }
      final productName = '${device['productName'] ?? ''}'.trim().toLowerCase();
      final manufacturer = '${device['manufacturerName'] ?? ''}'
          .trim()
          .toLowerCase();
      if (name.isNotEmpty &&
          (name == productName ||
              name == '$manufacturer $productName'.trim())) {
        return true;
      }
    }
    return false;
  }

  /// True when the saved printer is plugged in, false when its vendor and
  /// product are absent, null when this list cannot prove either way.
  static bool? _androidUsbAttachment(
    UsbPrinterConfig config,
    List<Map<String, dynamic>> devices,
  ) {
    if (_androidUsbStillAttached(config, devices)) return true;
    final parts = config.address.split(':');
    if (parts.length == 2 &&
        int.tryParse(parts[0].trim()) != null &&
        int.tryParse(parts[1].trim()) != null) {
      return false;
    }
    return null;
  }

  static Future<void> stopBluetoothScan() async {
    await PrinterScanRelease.bluetooth(
      stopBluetooth: () async {
        try {
          await _thermal.stopScan();
        } catch (_) {
          // Best-effort — scan may already be stopped.
        }
      },
    );
  }

  static Future<void> _releasePrinterDiscovery(ConnectionType type) async {
    if (type == ConnectionType.BLE) {
      await stopBluetoothScan();
      return;
    }
    if (type == ConnectionType.USB) {
      await PrinterScanRelease.usbListing(
        windows: Platform.isWindows,
        stopUsbOnly: () async {
          try {
            await PrinterManager.instance.stopScan(
              stopBle: false,
              stopUsb: true,
            );
          } catch (_) {
            // The list already returned. A later scan replaces the timer.
          }
        },
      );
    }
  }

  static UsbPrinterDevice _toDevice(Printer printer) {
    final isBle = printer.connectionType == ConnectionType.BLE;
    return UsbPrinterDevice(
      name: printer.name ?? 'Receipt printer',
      address: _printerAddress(printer),
      connection: isBle
          ? PosPrinterConnection.bluetooth
          : PosPrinterConnection.usb,
      printable: true,
      source: isBle ? 'bluetooth' : 'usb',
      // Android USB reports isConnected false until the port is opened.
      // A printer that is in the USB list is connected, same as before.
      reachable: isBle ? (printer.isConnected ?? true) : true,
    );
  }

  /// Soft health check. Paper state comes only from the printer's paper-end
  /// sensor (or the driver's paper-empty bit). Estimated roll length is not used.
  static Future<PrinterHealth> probe({bool allowBluetoothScan = false}) async {
    try {
      return await _probeDevice(allowBluetoothScan: allowBluetoothScan);
    } catch (error) {
      UsbPrinterConfig? config;
      try {
        config = await UsbPrinterStorage.load();
      } catch (_) {}
      return PrinterHealth(
        state: PrinterHealthState.error,
        config: config,
        message: 'Could not check printer status. ${error.toString()}',
        lastCheckedAt: DateTime.now(),
      );
    }
  }

  static Printer? _lastResolvedPrinter;
  static bool bleLinkIsLive = false;
  static Future<void> _bluetoothChain = Future<void>.value();

  static Future<PrinterHealth> _probeDevice({
    bool allowBluetoothScan = false,
  }) async {
    final checkedAt = DateTime.now();
    if (!isSupported) {
      return PrinterHealth(
        state: PrinterHealthState.unsupported,
        message: unsupportedMessage,
        lastCheckedAt: checkedAt,
      );
    }

    final config = await UsbPrinterStorage.load();
    if (config == null || config.name.trim().isEmpty) {
      WindowsUsbConnectionStability.shared.reset();
      return PrinterHealth(
        state: PrinterHealthState.none,
        message: thermalPrinterMissingMessage(),
        lastCheckedAt: checkedAt,
      );
    }
    final windowsUsb =
        Platform.isWindows && config.connection == PosPrinterConnection.usb;
    if (!windowsUsb) WindowsUsbConnectionStability.shared.reset();

    if (config.connection == PosPrinterConnection.smartpos) {
      return _probeSmartPos(config, checkedAt);
    }

    if (config.connection == PosPrinterConnection.bluetooth) {
      return _probeBluetooth(
        config,
        checkedAt,
        allowScan: allowBluetoothScan,
      ).timeout(
        Duration(seconds: allowBluetoothScan ? 25 : 6),
        onTimeout: () =>
            _disconnectedHealth(config, checkedAt, bluetooth: true),
      );
    }

    if (Platform.isAndroid && config.connection == PosPrinterConnection.usb) {
      final live = await _androidAttachedUsb();
      if (live != null) {
        final attached = _androidUsbAttachment(config, live);
        if (attached == false) {
          return PrinterHealth(
            state: PrinterHealthState.missing,
            config: config,
            message: thermalPrinterConnectError(config.name),
            issues: const ['offline', 'missing'],
            lastCheckedAt: checkedAt,
          );
        }
        if (attached == true) {
          return PrinterHealth(
            state: PrinterHealthState.ready,
            config: config,
            message: 'Ready',
            lastCheckedAt: checkedAt,
          );
        }
      }
    }

    if (config.connection == PosPrinterConnection.network) {
      final host = (config.host ?? '').trim();
      if (host.isEmpty) {
        return PrinterHealth(
          state: PrinterHealthState.none,
          config: config,
          message: thermalPrinterMissingMessage(),
          lastCheckedAt: checkedAt,
        );
      }
      try {
        await NetworkPrinter.probe(
          host,
          config.port,
          timeout: const Duration(milliseconds: 1500),
        );
        return PrinterHealth(
          state: PrinterHealthState.ready,
          config: config,
          message: 'Ready · ${config.networkEndpoint}',
          lastCheckedAt: checkedAt,
        );
      } catch (e) {
        return PrinterHealth(
          state: PrinterHealthState.missing,
          config: config,
          message: thermalPrinterConnectNetworkError(
            config.name,
            config.networkEndpoint,
          ),
          issues: const ['offline', 'missing'],
          lastCheckedAt: checkedAt,
        );
      }
    }

    // Windows USB presence is the plugged-in interface. One missed sample does
    // not change a printer that was ready.
    if (windowsUsb) {
      final spooler = await WindowsPrinterQueue.lookup(config.name);
      final issues = <String>[
        if (!spooler.present) 'missing',
        if (spooler.offline) 'offline',
        if (spooler.paperOut) 'paper_out',
      ];
      return WindowsUsbConnectionStability.shared.apply(
        PrinterHealth(
          state: !spooler.present || spooler.offline
              ? PrinterHealthState.missing
              : spooler.paperOut
              ? PrinterHealthState.attention
              : PrinterHealthState.ready,
          config: config,
          issues: issues,
          message: issues.isEmpty
              ? 'Ready'
              : PrinterHealth.messageForIssues(issues),
          lastCheckedAt: checkedAt,
        ),
      );
    }

    final device = await _findMappedDevice(config);
    if (device == null) {
      return PrinterHealth(
        state: PrinterHealthState.missing,
        config: config,
        message: thermalPrinterConnectError(config.name),
        issues: const ['missing'],
        lastCheckedAt: checkedAt,
      );
    }

    if (!device.printable) {
      return PrinterHealth(
        state: PrinterHealthState.notPrintable,
        config: config,
        device: device,
        message: thermalPrinterNeedsSystemQueueMessage(),
        issues: const ['attention'],
        lastCheckedAt: checkedAt,
      );
    }

    var issues = List<String>.from(device.issues);
    var cupsState = device.cupsState;
    var statusMessage = device.statusMessage;

    if (Platform.isMacOS &&
        (device.source == 'cups' || config.source == 'cups')) {
      final queue = device.address.trim().isNotEmpty
          ? device.address
          : device.name;
      final status = await MacosUsbDiscovery.getPrinterStatus(queue);
      if (status != null) {
        final found = status['found'] == true;
        if (!found) {
          return PrinterHealth(
            state: PrinterHealthState.missing,
            config: config,
            device: device,
            message:
                status['message']?.toString() ??
                thermalPrinterConnectError(config.name),
            issues: const ['missing'],
            lastCheckedAt: checkedAt,
          );
        }
        cupsState = status['state']?.toString() ?? cupsState;
        issues = (status['issues'] as List<dynamic>? ?? [])
            .map((e) => e.toString())
            .where((e) => e.isNotEmpty)
            .toList();
        statusMessage = status['message']?.toString() ?? statusMessage;
      }
    }

    if (issues.isNotEmpty) {
      return PrinterHealth(
        state: PrinterHealthState.attention,
        config: config,
        device: device,
        cupsState: cupsState,
        issues: issues,
        message: statusMessage ?? PrinterHealth.messageForIssues(issues),
        lastCheckedAt: checkedAt,
      );
    }

    if (!device.reachable) {
      return PrinterHealth(
        state: PrinterHealthState.missing,
        config: config,
        device: device,
        message: thermalPrinterConnectError(config.name),
        issues: const ['offline', 'missing'],
        lastCheckedAt: checkedAt,
      );
    }

    return PrinterHealth(
      state: PrinterHealthState.ready,
      config: config,
      device: device,
      cupsState: cupsState,
      message: statusMessage ?? 'Ready',
      lastCheckedAt: checkedAt,
    );
  }

  static Future<PrinterHealth> _probeSmartPos(
    UsbPrinterConfig config,
    DateTime checkedAt,
  ) async {
    if (!Platform.isAndroid) {
      return PrinterHealth(
        state: PrinterHealthState.missing,
        config: config,
        message:
            'Built-in printer is available on Android SmartPOS / iMin terminals',
        issues: const ['missing'],
        lastCheckedAt: checkedAt,
      );
    }
    try {
      final status =
          (await _smartPosChannel
                      .invokeMethod<String>('getPrinterStatus')
                      .timeout(const Duration(seconds: 4)) ??
                  '')
              .trim()
              .toLowerCase();
      return switch (status) {
        'ready' || 'printing' => PrinterHealth(
          state: PrinterHealthState.ready,
          config: config,
          message: status == 'printing' ? 'Printing' : 'Ready',
          lastCheckedAt: checkedAt,
        ),
        'paperout' => PrinterHealth(
          state: PrinterHealthState.attention,
          config: config,
          message: 'Printer paper roll is finished.',
          issues: const ['paper_out'],
          lastCheckedAt: checkedAt,
        ),
        'overheated' => PrinterHealth(
          state: PrinterHealthState.attention,
          config: config,
          message: 'Built-in printer is overheated. Allow it to cool.',
          issues: const ['offline'],
          lastCheckedAt: checkedAt,
        ),
        'coveropen' => PrinterHealth(
          state: PrinterHealthState.attention,
          config: config,
          message: 'Close the printer cover, then try again.',
          issues: const ['offline'],
          lastCheckedAt: checkedAt,
        ),
        _ => PrinterHealth(
          state: PrinterHealthState.missing,
          config: config,
          message:
              'Built-in printer is not ready. Open Printer setup → Built-in, then Test print.',
          issues: const ['offline', 'missing'],
          lastCheckedAt: checkedAt,
        ),
      };
    } catch (e) {
      return PrinterHealth(
        state: PrinterHealthState.missing,
        config: config,
        message: e.toString(),
        issues: const ['offline', 'missing'],
        lastCheckedAt: checkedAt,
      );
    }
  }

  static PrinterHealth _disconnectedHealth(
    UsbPrinterConfig config,
    DateTime checkedAt, {
    required bool bluetooth,
  }) {
    return PrinterHealth(
      state: PrinterHealthState.missing,
      config: config,
      message: thermalPrinterConnectError(config.name, bluetooth: bluetooth),
      issues: const ['offline', 'missing'],
      lastCheckedAt: checkedAt,
    );
  }

  static Future<PrinterHealth> _probeBluetooth(
    UsbPrinterConfig config,
    DateTime checkedAt, {
    required bool allowScan,
  }) => _withBluetooth(() async {
    final printer = _bluetoothPrinterFromConfig(config);
    if (printer == null) {
      return _disconnectedHealth(config, checkedAt, bluetooth: true);
    }
    final radioOn = await _bluetoothRadioOn();
    if (radioOn == false) {
      await _dropBluetooth(printer);
      return _disconnectedHealth(config, checkedAt, bluetooth: true);
    }
    try {
      if (await PrinterManager.instance
          .isConnected(printer)
          .timeout(const Duration(seconds: 2))) {
        final services = await _prepareBluetoothServices(printer);
        _rememberBluetooth(printer);
        return _bluetoothPaperHealth(
          config,
          checkedAt,
          await _bluetoothPaperSensor(services),
        );
      }
    } catch (_) {}

    // A health poll must not start a BLE scan. Scanning drops a live link.
    // [allowScan] only means "try the saved address once" (open, resume, setup).
    if (!allowScan) {
      bleLinkIsLive = false;
      return _disconnectedHealth(config, checkedAt, bluetooth: true);
    }

    final connected = await _connectBluetooth(printer);
    if (!connected) {
      bleLinkIsLive = false;
      return _disconnectedHealth(config, checkedAt, bluetooth: true);
    }
    late List<BleService> services;
    try {
      services = await _prepareBluetoothServices(printer);
    } catch (_) {
      await _dropBluetooth(printer);
      return _disconnectedHealth(config, checkedAt, bluetooth: true);
    }
    _rememberBluetooth(printer);
    return _bluetoothPaperHealth(
      config,
      checkedAt,
      await _bluetoothPaperSensor(services),
    );
  });

  static PrinterHealth _bluetoothPaperHealth(
    UsbPrinterConfig config,
    DateTime checkedAt,
    PrinterPaperSensor paper,
  ) => PrinterHealth(
    state: paper == PrinterPaperSensor.empty
        ? PrinterHealthState.attention
        : PrinterHealthState.ready,
    config: config,
    message: paper == PrinterPaperSensor.empty
        ? 'Printer paper roll is finished.'
        : paper == PrinterPaperSensor.present
        ? 'Ready'
        : 'Connected ? Paper status unavailable',
    issues: paper == PrinterPaperSensor.empty ? const ['paper_out'] : const [],
    lastCheckedAt: checkedAt,
  );

  static Future<PrinterPaperSensor> _bluetoothPaperSensor(
    List<BleService> services,
  ) async {
    // Match the service used by _writeBluetooth; never query another device
    // service (battery/device information values are not printer status).
    for (final service in services) {
      final writers = service.characteristics.where(
        (c) => c.properties.any((p) => p.name == 'write'),
      );
      if (writers.isEmpty) continue;
      final receivers = service.characteristics.where(
        (c) =>
            c.properties.any((p) => p.name == 'notify' || p.name == 'indicate'),
      );
      if (receivers.isEmpty) return PrinterPaperSensor.unknown;
      final receiver = receivers.first;
      final notifications = receiver.notifications.isSupported
          ? receiver.notifications
          : receiver.indications;
      // Keep device notifications enabled; cancel only our local listener so
      // other consumers of this characteristic are not unsubscribed.
      return queryBluetoothPaperSensor(
        replies: receiver.onValueReceived,
        subscribe: () =>
            notifications.subscribe(timeout: const Duration(milliseconds: 800)),
        request: () => writers.first.write([
          0x10,
          0x04,
          0x04,
        ], timeout: const Duration(milliseconds: 800)),
      );
    }
    return PrinterPaperSensor.unknown;
  }

  /// Sends raw ESC/POS to the saved printer. Used for scale stickers.
  static Future<void> printEscPos(List<int> bytes) async {
    final config = await UsbPrinterStorage.load();
    if (config == null) {
      throw StateError(thermalPrinterMissingMessage());
    }
    await _dispatchPrintBytes(config: config, bytes: bytes);
  }

  /// Short ESC/POS slip — no order API required.
  static Future<PrinterHealth> printTestPage({
    String? restaurantName,
    String? branchName,
    String? terminalName,
  }) async {
    await _prepareBuiltInPaper();
    final health = await probe(allowBluetoothScan: true);
    final config = health.config ?? await UsbPrinterStorage.load();
    if (config == null) {
      return health;
    }

    // LAN: still attempt a test send even if the soft TCP probe failed.
    final networkReady =
        config.connection == PosPrinterConnection.network &&
        (config.host ?? '').trim().isNotEmpty;
    if (!health.canTestPrint && !networkReady) {
      return health;
    }

    try {
      final bytes = _buildTestPrintBytes(
        restaurantName: restaurantName,
        branchName: branchName,
        terminalName: terminalName,
        printerName: health.displayName,
      );
      await _dispatchPrintBytes(config: config, bytes: bytes);

      await Future<void>.delayed(const Duration(milliseconds: 600));
      final after = await probe();

      if (!after.hasIssue) {
        return after.copyWith(
          message: 'Test print sent',
          jobSubmitted: true,
          lastCheckedAt: DateTime.now(),
        );
      }

      final detail = after.message?.trim();
      return after.copyWith(
        jobSubmitted: true,
        message: (detail == null || detail.isEmpty || detail == 'Ready')
            ? 'Test print was queued, but the printer is not ready.'
            : 'Test print was queued, but $detail',
        lastCheckedAt: DateTime.now(),
      );
    } catch (e) {
      final raw = e.toString().replaceFirst('Bad state: ', '');
      final issues = PrinterHealth.issuesFromErrorMessage(raw);

      try {
        await Future<void>.delayed(const Duration(milliseconds: 250));
        final after = await probe();
        if (after.hasIssue) {
          return after.copyWith(
            state: after.state == PrinterHealthState.ready
                ? PrinterHealthState.error
                : after.state,
            issues: after.issues.isNotEmpty ? after.issues : issues,
            message:
                after.message ??
                PrinterHealth.messageForIssues(issues, fallback: raw),
            jobSubmitted: false,
            lastCheckedAt: DateTime.now(),
          );
        }
      } catch (_) {}

      return PrinterHealth(
        state: PrinterHealthState.error,
        config: config,
        device: health.device,
        cupsState: health.cupsState,
        issues: issues,
        message: PrinterHealth.messageForIssues(issues, fallback: raw),
        lastCheckedAt: DateTime.now(),
        jobSubmitted: false,
      );
    }
  }

  static List<int> _buildTestPrintBytes({
    String? restaurantName,
    String? branchName,
    String? terminalName,
    required String printerName,
  }) {
    final builder = EscPosBuilder(
      typography: ReceiptTypography(receiptWidth: '80mm', fontSize: 'normal'),
      enableCurrencyGlyphs: false,
    );
    final now = DateTime.now();
    final stamp =
        '${now.year.toString().padLeft(4, '0')}-'
        '${now.month.toString().padLeft(2, '0')}-'
        '${now.day.toString().padLeft(2, '0')} '
        '${now.hour.toString().padLeft(2, '0')}:'
        '${now.minute.toString().padLeft(2, '0')}';

    builder.initialize();
    builder.alignCenter();
    builder.applyBlockStyle('title');
    builder.text('TEST PRINT');
    builder.clearBlockStyle('title');
    builder.blankLine();
    builder.alignLeft();
    if (restaurantName != null && restaurantName.trim().isNotEmpty) {
      builder.text(restaurantName.trim());
    }
    if (branchName != null && branchName.trim().isNotEmpty) {
      builder.text(branchName.trim());
    }
    if (terminalName != null && terminalName.trim().isNotEmpty) {
      builder.text('Terminal: ${terminalName.trim()}');
    }
    builder.text('Printer: $printerName');
    builder.text(stamp);
    builder.blankLine();
    builder.alignCenter();
    builder.text('If you can read this,');
    builder.text('the POS printer is working.');
    builder.feed(3);
    builder.cut();
    return builder.build();
  }

  static Future<void> printReceipt({
    required PosSession session,
    required String serverUrl,
    required int orderId,
    String? orderNumber,
  }) async {
    final timing = Stopwatch()..start();
    await _prepareBuiltInPaper();
    final config = await UsbPrinterStorage.load();
    if (config == null) {
      throw StateError(thermalPrinterMissingMessage());
    }

    final bytes = await _buildReceiptBytesFromServer(
      session: session,
      serverUrl: serverUrl,
      orderId: orderId,
    );
    final preparedMs = timing.elapsedMilliseconds;

    if (bytes.isEmpty) {
      throw const PrintSkipped('Receipt has no printable content.');
    }

    await _dispatchPrintBytes(config: config, bytes: bytes);
    debugPrint(
      '[PRINT] receipt $orderId: prepare=${preparedMs}ms, '
      'delivery=${timing.elapsedMilliseconds - preparedMs}ms, '
      'bytes=${bytes.length}, connection=${config.connection.name}',
    );
  }

  /// Reprint by scanned order number (USB wedge / QR).
  static Future<void> printOrderByNumber({
    required PosSession session,
    required String orderNumber,
    bool handoff = false,
  }) async {
    await _prepareBuiltInPaper();
    final config = await UsbPrinterStorage.load();
    if (config == null) {
      throw StateError(thermalPrinterMissingMessage());
    }

    final data = await PosApi().fetchReceiptByOrderNumber(
      session,
      orderNumber: orderNumber,
      handoff: handoff,
    );
    final bytes = await _bytesFromOnlinePayload(data);
    if (bytes.isEmpty) {
      throw const PrintSkipped('Receipt has no printable content.');
    }

    await _dispatchPrintBytes(config: config, bytes: bytes);
  }

  /// Print kitchen KOT slips on the POS local thermal (one slip per kitchen).
  static Future<int> printKotByOrderNumber({
    required PosSession session,
    required String orderNumber,
  }) async {
    await _prepareBuiltInPaper();
    final config = await UsbPrinterStorage.load();
    if (config == null) {
      throw StateError(thermalPrinterMissingMessage());
    }

    Map<String, dynamic> data;
    try {
      data = await PosApi().fetchKotByOrderNumber(
        session,
        orderNumber: orderNumber,
      );
    } on PosApiException catch (error) {
      if (error.isPrintingDisabled) {
        throw PrintSkipped(error.message);
      }
      rethrow;
    }
    final slips = data['slips'];
    if (slips is! List || slips.isEmpty) {
      throw const PrintSkipped('No KOT slips to print.');
    }

    var printed = 0;
    for (final entry in slips) {
      if (entry is! Map) continue;
      final bytes = await _bytesFromOnlinePayload(
        Map<String, dynamic>.from(entry),
      );
      if (bytes.isEmpty) continue;

      await _dispatchPrintBytes(config: config, bytes: bytes);
      printed++;
    }

    if (printed == 0) {
      throw const PrintSkipped('KOT has no printable content.');
    }

    return printed;
  }

  static Future<void> printOfflineReceipt({
    required PosBootstrap bootstrap,
    required PendingOrder order,
  }) async {
    await _prepareBuiltInPaper();
    final config = await UsbPrinterStorage.load();
    if (config == null) {
      throw StateError(thermalPrinterMissingMessage());
    }

    final bytes = await _buildOfflineReceiptBytes(
      bootstrap: bootstrap,
      order: order,
    );

    if (bytes.isEmpty) {
      throw StateError('Offline receipt has no printable content.');
    }

    await _dispatchOfflineBytes(config: config, bytes: bytes);
  }

  /// Kitchen ticket from the cart saved on this device. No server call.
  static Future<void> printOfflineKot({
    required PosBootstrap bootstrap,
    required PendingOrder order,
  }) async {
    await _prepareBuiltInPaper();
    final config = await UsbPrinterStorage.load();
    if (config == null) {
      throw StateError(thermalPrinterMissingMessage());
    }
    final bytes = OfflineKotBuilder.buildBytes(
      bootstrap: bootstrap,
      order: order,
    );
    if (bytes.isEmpty) {
      throw StateError('Offline kitchen ticket has no items to print.');
    }
    await _dispatchOfflineBytes(config: config, bytes: bytes);
  }

  static Future<void> printPaymentQrSlip({
    required PosSession session,
    required String serverUrl,
    required int orderId,
  }) async {
    await _prepareBuiltInPaper();
    final config = await UsbPrinterStorage.load();
    if (config == null) {
      throw StateError(thermalPrinterMissingMessage());
    }

    final bytes = await _buildPaymentQrBytesFromServer(
      session: session,
      serverUrl: serverUrl,
      orderId: orderId,
    );

    if (bytes.isEmpty) {
      throw StateError('Payment QR slip has no printable content.');
    }

    await _dispatchPrintBytes(config: config, bytes: bytes);
  }

  static Future<void> printThermalReport({
    required PosSession session,
    required String serverUrl,
    required String type,
    String? dateFrom,
    String? dateTo,
    String? timeFrom,
    String? timeTo,
    bool excludeIncomplete = false,
  }) async {
    await _prepareBuiltInPaper();
    final config = await UsbPrinterStorage.load();
    if (config == null) {
      throw StateError(thermalPrinterMissingMessage());
    }

    PosReportFilters.beginRequest();
    final bytes = await _buildThermalReportBytesFromServer(
      session: session,
      serverUrl: serverUrl,
      type: type,
      dateFrom: dateFrom,
      dateTo: dateTo,
      timeFrom: timeFrom,
      timeTo: timeTo,
      excludeIncomplete: excludeIncomplete,
    );

    if (bytes.isEmpty) {
      throw StateError('Report has no printable content.');
    }

    await _dispatchPrintBytes(config: config, bytes: bytes);
  }

  static Future<void> openCashDrawer() async {
    await _prepareBuiltInPaper();
    final config = await UsbPrinterStorage.load();
    if (config == null) {
      throw StateError(thermalPrinterMissingMessage());
    }
    final builder = EscPosBuilder(
      typography: ReceiptTypography(receiptWidth: '80mm', fontSize: 'normal'),
      enableCurrencyGlyphs: false,
    );
    builder.initialize();
    builder.openDrawer();
    await _dispatchPrintBytes(config: config, bytes: builder.build());
  }

  /// Prints the server print object as returned. Paper and font come from
  /// that object, then from the saved bootstrap settings.
  static Future<List<int>> _bytesFromOnlinePayload(
    Map<String, dynamic> data,
  ) async {
    final payload = PrintObjectExecutor.payloadFrom(data);
    final commands = PrintObjectExecutor.commandsFromPayload(payload);
    if (commands.isEmpty) return const [];
    return PrintObjectExecutor.fromPayload(payload).buildBytes(commands);
  }

  static Future<void> _dispatchOfflineBytes({
    required UsbPrinterConfig config,
    required List<int> bytes,
  }) async {
    Object? lastError;
    for (var attempt = 0; attempt < 3; attempt++) {
      try {
        await _dispatchPrintBytes(config: config, bytes: bytes);
        return;
      } catch (error) {
        lastError = error;
        final text = error.toString().toLowerCase();
        if (text.contains('paper') || text.contains('cover')) rethrow;
        if (attempt == 2) break;
        await Future<void>.delayed(Duration(milliseconds: 350 * (attempt + 1)));
      }
    }
    throw lastError ?? StateError('Built-in printer is unavailable.');
  }

  static Future<void> _dispatchPrintBytes({
    required UsbPrinterConfig config,
    required List<int> bytes,
  }) async {
    final payload = config.connection == PosPrinterConnection.smartpos
        ? ThermalTextEncoder.withoutUserDefinedChars(bytes)
        : bytes;
    await _sendPrintBytes(config: config, bytes: payload);
  }

  static Future<void> _sendSmartPosBytes(List<int> bytes) async {
    if (!Platform.isAndroid) {
      throw StateError(
        'Built-in printer is only available on Android SmartPOS / iMin terminals.',
      );
    }
    try {
      await _smartPosChannel.invokeMethod<int>(
        'printEscPos',
        Uint8List.fromList(bytes),
      );
      return;
    } on MissingPluginException {
      // Fall through to a local USB printer when the SDK is not bundled.
    } on PlatformException catch (error) {
      if (error.code != 'SMARTPOS_UNAVAILABLE') {
        throw StateError(
          error.message?.trim().isNotEmpty == true
              ? error.message!
              : 'Built-in printer failed (${error.code}).',
        );
      }
    }

    final usb = await listUsbPrinters();
    UsbPrinterDevice? device;
    for (final item in usb) {
      if (item.printable) {
        device = item;
        break;
      }
    }
    if (device == null) {
      throw StateError(
        'Built-in printer is unavailable. Connect USB or choose Bluetooth / LAN.',
      );
    }
    await _sendPrintBytes(
      config: UsbPrinterConfig(
        name: device.name,
        address: device.address,
        connection: PosPrinterConnection.usb,
        source: device.source,
      ),
      bytes: bytes,
    );
  }

  static Future<void> _sendPrintBytes({
    required UsbPrinterConfig config,
    required List<int> bytes,
  }) async {
    if (Platform.isWindows && config.connection == PosPrinterConnection.usb) {
      await WindowsPrinterQueue.send(config.name, bytes);
      return;
    }
    if (config.connection == PosPrinterConnection.smartpos) {
      await _sendSmartPosBytes(bytes);
      return;
    }

    if (config.connection == PosPrinterConnection.network) {
      final host = (config.host ?? '').trim();
      if (host.isEmpty) {
        throw StateError(thermalPrinterMissingMessage());
      }
      await NetworkPrinter.sendBytes(host, config.port, bytes);
      return;
    }

    if (Platform.isMacOS && config.connection == PosPrinterConnection.usb) {
      await _printBytesMacOS(config: config, bytes: bytes);
      return;
    }

    if (config.connection == PosPrinterConnection.bluetooth) {
      await _printBluetooth(config, bytes);
      return;
    }

    final saved = await _resolveSavedPrinter();
    if (saved == null) {
      throw StateError(
        thermalPrinterConnectError(
          config.name,
          bluetooth: config.connection == PosPrinterConnection.bluetooth,
        ),
      );
    }

    try {
      await _ensureThermalConnected(saved);
      await _writeThermal(saved, bytes);
    } catch (_) {
      if (identical(_lastResolvedPrinter, saved)) {
        _lastResolvedPrinter = null;
      }
      // Do not resend: the spooler may already have accepted this receipt.
      rethrow;
    }
  }

  static Future<void> _printBytesMacOS({
    required UsbPrinterConfig config,
    required List<int> bytes,
  }) async {
    final device = await _findMappedDevice(config);
    if (device == null) {
      throw StateError(thermalPrinterConnectError(config.name));
    }

    final source = device.source == 'cups' || config.source == 'cups'
        ? 'cups'
        : device.source;
    if (device.printable && source == 'cups') {
      final queueName = device.address.trim().isNotEmpty
          ? device.address
          : device.name;
      await MacosUsbDiscovery.printRawBytes(queueName: queueName, bytes: bytes);
      return;
    }

    if (!device.printable) {
      throw StateError(thermalPrinterNeedsSystemQueueMessage());
    }

    final printer = await _resolveSavedPrinter();
    if (printer == null) {
      throw StateError(thermalPrinterConnectError(config.name));
    }

    await _ensureThermalConnected(printer);
    await _writeThermal(printer, bytes);
  }

  static Future<UsbPrinterDevice?> _findMappedDevice(
    UsbPrinterConfig config,
  ) async {
    final devices = await listUsbPrinters();
    if (devices.isEmpty) {
      return null;
    }

    final targetName = config.name.trim().toLowerCase();
    final targetAddress = config.address.trim();

    for (final device in devices) {
      if (device.name.trim().toLowerCase() != targetName) {
        continue;
      }
      if (targetAddress.isEmpty || device.address == targetAddress) {
        return device;
      }
    }

    for (final device in devices) {
      if (device.name.trim().toLowerCase() == targetName) {
        return device;
      }
    }

    return null;
  }

  static Printer? _bluetoothPrinterFromConfig(UsbPrinterConfig config) {
    final address = config.address.trim();
    if (address.isEmpty || address == 'N/A') {
      final cached = _lastResolvedPrinter;
      if (cached != null && _matchesSavedPrinter(cached, config)) return cached;
      return null;
    }
    return Printer(
      name: config.name,
      address: address,
      connectionType: ConnectionType.BLE,
    );
  }

  static Future<T> _withBluetooth<T>(Future<T> Function() action) {
    final previous = _bluetoothChain;
    final gate = Completer<void>();
    _bluetoothChain = gate.future;
    return previous
        .catchError((Object _) {})
        .then((_) => action())
        .whenComplete(gate.complete);
  }

  /// True when the Android radio is on, false when it is off, null when this
  /// device cannot tell. A live printer stays up until the radio is off.
  static Future<bool?> _bluetoothRadioOn() async {
    if (kIsWeb || !Platform.isAndroid) return null;
    try {
      return await _bluetoothChannel
          .invokeMethod<bool>('isRadioOn')
          .timeout(const Duration(seconds: 2));
    } on MissingPluginException {
      return null;
    } catch (error) {
      debugPrint('[PRINT] bluetooth radio check failed: $error');
      return null;
    }
  }

  static Future<void> _dropBluetooth(Printer printer) async {
    bleLinkIsLive = false;
    try {
      await _thermal.disconnect(printer).timeout(const Duration(seconds: 3));
    } catch (_) {}
  }

  static void _rememberBluetooth(Printer printer) {
    _lastResolvedPrinter = printer;
    bleLinkIsLive = true;
  }

  /// Connect the saved BLE address. Does not scan.
  static Future<bool> _connectBluetooth(Printer printer) async {
    final manager = PrinterManager.instance;
    try {
      if (await manager
          .isConnected(printer)
          .timeout(const Duration(seconds: 2))) {
        return true;
      }
    } catch (_) {}
    try {
      await stopBluetoothScan().timeout(const Duration(seconds: 2));
    } catch (_) {}
    try {
      final connected = await _thermal
          .connect(
            printer,
            connectionStabilizationDelay: const Duration(seconds: 12),
          )
          .timeout(const Duration(seconds: 20), onTimeout: () => false);
      if (connected) return true;
      return await manager
          .isConnected(printer)
          .timeout(const Duration(seconds: 2));
    } catch (_) {
      return false;
    }
  }

  static Future<void> _printBluetooth(
    UsbPrinterConfig config,
    List<int> bytes,
  ) {
    final printer = _bluetoothPrinterFromConfig(config);
    if (printer == null) {
      throw StateError(
        thermalPrinterConnectError(config.name, bluetooth: true),
      );
    }
    return _withBluetooth(() async {
      try {
        await sendBluetoothPrint(
          isConnected: () => PrinterManager.instance
              .isConnected(printer)
              .timeout(const Duration(seconds: 2)),
          connect: () => _connectBluetooth(printer),
          write: () async {
            // Recover a stale GATT session before any receipt bytes are sent.
            final services = await _prepareBluetoothServices(printer);
            if (await _bluetoothPaperSensor(services) ==
                PrinterPaperSensor.empty) {
              throw StateError(
                'Printer paper roll is finished. Load paper and retry.',
              );
            }
            await _writeBluetooth(printer, bytes, services);
          },
          connectionError: thermalPrinterConnectError(
            config.name,
            bluetooth: true,
          ),
        );
        _rememberBluetooth(printer);
      } catch (error) {
        if (!isPrinterPaperOut(error)) await _dropBluetooth(printer);
        rethrow;
      }
    });
  }

  // The thermal plugin catches BLE write errors and returns success. Write
  // through its underlying device API so failed/partial tickets stay pending.
  static Future<List<BleService>> _prepareBluetoothServices(
    Printer printer,
  ) async {
    Future<List<BleService>> discover(Duration timeout) async {
      final services = await printer.discoverServices().timeout(timeout);
      if (!services.any(
        (service) => service.characteristics.any(
          (characteristic) => characteristic.properties.any(
            (property) => property.name == 'write',
          ),
        ),
      )) {
        throw StateError('Bluetooth printer has no writable characteristic.');
      }
      return services;
    }

    try {
      return await discover(const Duration(seconds: 8));
    } catch (_) {
      await _dropBluetooth(printer);
      if (!await _connectBluetooth(printer)) {
        throw StateError('Could not reconnect to the Bluetooth printer.');
      }
      return await discover(const Duration(seconds: 15));
    }
  }

  static Future<void> _writeBluetooth(
    Printer printer,
    List<int> bytes,
    List<BleService> services,
  ) async {
    for (final service in services) {
      for (final characteristic in service.characteristics) {
        if (!characteristic.properties.any(
          (property) => property.name == 'write',
        )) {
          continue;
        }
        // Conservative chunks avoid MTU negotiation failures on POS printers.
        for (var offset = 0; offset < bytes.length; offset += 20) {
          final end = offset + 20 < bytes.length ? offset + 20 : bytes.length;
          await characteristic
              .write(Uint8List.fromList(bytes.sublist(offset, end)))
              .timeout(const Duration(seconds: 5));
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        return;
      }
    }
    throw StateError('Bluetooth printer has no writable characteristic.');
  }

  /// Ensure the plugin has an open transport to [printer].
  ///
  /// Android USB: plugin `connect` often returns `false` — poll until permission
  /// is granted. Bluetooth: wait for a real BLE connection with a longer timeout.
  static Future<void> _writeThermal(Printer printer, List<int> bytes) async {
    try {
      await _thermal.printData(printer, bytes, longData: true);
    } catch (error) {
      throw StateError('printer write failed: $error');
    }
  }

  static Future<void> _ensureThermalConnected(Printer printer) async {
    final isBle = printer.connectionType == ConnectionType.BLE;

    if (Platform.isWindows && !isBle) {
      return;
    }

    final manager = PrinterManager.instance;
    if (await manager.isConnected(printer)) {
      _lastResolvedPrinter = printer;
      bleLinkIsLive = true;
      return;
    }

    // Stop any active BLE scan so connect is not starved on Android/iOS.
    if (isBle) {
      await stopBluetoothScan();
    }

    final connected = await _thermal.connect(
      printer,
      connectionStabilizationDelay: isBle ? const Duration(seconds: 12) : null,
    );

    if (connected || await manager.isConnected(printer)) {
      _lastResolvedPrinter = printer;
      bleLinkIsLive = true;
      return;
    }

    final pollSeconds = isBle ? 15 : (Platform.isAndroid ? 20 : 0);
    if (pollSeconds > 0) {
      final deadline = DateTime.now().add(Duration(seconds: pollSeconds));
      while (DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 250));
        if (await manager.isConnected(printer)) {
          _lastResolvedPrinter = printer;
          bleLinkIsLive = true;
          return;
        }
      }
    }

    throw StateError(
      thermalPrinterConnectError(
        printer.name ?? 'Receipt printer',
        bluetooth: isBle,
      ),
    );
  }

  static Future<List<int>> _buildPaymentQrBytesFromServer({
    required PosSession session,
    required String serverUrl,
    required int orderId,
  }) async {
    final uri = Uri.parse(
      '$serverUrl/api/v1/pos/orders/$orderId/payment/qr/print',
    );
    final response = await http.get(
      uri,
      headers: {
        'Accept': 'application/json',
        'Authorization': 'Bearer ${session.token}',
        'X-Restaurant-Id': '${session.restaurantId}',
        'X-Branch-Id': '${session.branchId}',
      },
    );

    if (response.statusCode != 200) {
      throw StateError(
        'Failed to fetch payment QR slip (${response.statusCode})',
      );
    }

    final json = jsonDecode(response.body) as Map<String, dynamic>;
    final data = json['data'] as Map<String, dynamic>? ?? json;
    final printObject = data;

    final executor = PrintObjectExecutor.fromPayload(printObject);
    return executor.buildBytes(
      PrintObjectExecutor.commandsFromPayload(printObject),
    );
  }

  static Future<List<int>> _buildThermalReportBytesFromServer({
    required PosSession session,
    required String serverUrl,
    required String type,
    String? dateFrom,
    String? dateTo,
    String? timeFrom,
    String? timeTo,
    bool excludeIncomplete = false,
  }) async {
    // Same thermal-print call as the slips that already print. Extra keys are
    // sent only when a time or the exclude option is set. A server that
    // rejects those keys is retried once without them.
    try {
      return await _fetchThermalReportBytes(
        session: session,
        serverUrl: serverUrl,
        type: type,
        dateFrom: dateFrom,
        dateTo: dateTo,
        timeFrom: timeFrom,
        timeTo: timeTo,
        excludeIncomplete: excludeIncomplete,
        includeExtraFilters: kPosReportExtraFilters,
      );
    } on PosReportFilterRejected {
      PosReportFilters.markIgnored();
      return _fetchThermalReportBytes(
        session: session,
        serverUrl: serverUrl,
        type: type,
        dateFrom: dateFrom,
        dateTo: dateTo,
        includeExtraFilters: false,
      );
    }
  }

  static Future<List<int>> _fetchThermalReportBytes({
    required PosSession session,
    required String serverUrl,
    required String type,
    String? dateFrom,
    String? dateTo,
    String? timeFrom,
    String? timeTo,
    bool excludeIncomplete = false,
    required bool includeExtraFilters,
  }) async {
    String? failure;
    for (final reportType in _thermalReportTypeAttempts(type)) {
      final params = thermalReportQuery(
        type: reportType,
        dateFrom: dateFrom ?? '',
        dateTo: dateTo ?? '',
        timeFrom: timeFrom,
        timeTo: timeTo,
        excludeIncomplete: excludeIncomplete,
        includeExtraFilters: includeExtraFilters,
      );
      if (dateFrom == null || dateFrom.isEmpty) params.remove('date_from');
      if (dateTo == null || dateTo.isEmpty) params.remove('date_to');

      final uri = Uri.parse(
        '$serverUrl/api/v1/pos/reports/thermal-print',
      ).replace(queryParameters: params);
      final response = await http.get(
        uri,
        headers: {
          'Accept': 'application/json',
          'Authorization': 'Bearer ${session.token}',
          'X-Restaurant-Id': '${session.restaurantId}',
          'X-Branch-Id': '${session.branchId}',
        },
      );

      final body = _jsonObject(response.body);
      if (response.statusCode != 200) {
        final sentExtra = params.containsKey('time_from') ||
            params.containsKey('time_to') ||
            params.containsKey('exclude_incomplete');
        if (sentExtra && reportQueryRejectedFilter(body)) {
          throw const PosReportFilterRejected();
        }
        failure = _thermalReportError(body, response.statusCode);
        const retryable = {400, 404, 405, 422};
        if (retryable.contains(response.statusCode)) continue;
        throw StateError(failure);
      }

      final data = _thermalReportDocument(body);
      var commands = PrintObjectExecutor.commandsFromPayload(data);
      if (commands.isEmpty && (type == 'staff' || type == 'voids')) {
        commands = _slipCommandsForReport(data, type);
      }
      if (commands.isEmpty) {
        commands = noDataReportCommands(
          _reportWindowLabel(dateFrom, dateTo, timeFrom, timeTo),
        );
      }
      commands = withCompletedScopeLine(data, commands);

      final executor = PrintObjectExecutor.fromPayload(data);
      final reportWidth = ReceiptTypography(
        receiptWidth: executor.paper,
        fontSize: executor.fontSize,
      ).lineWidth;
      return executor.buildBytes(
        wrapLongReportItemNames(data, commands, lineWidth: reportWidth),
      );
    }

    throw StateError(failure ?? 'Failed to fetch report');
  }

  static String _reportWindowLabel(
    String? dateFrom,
    String? dateTo,
    String? timeFrom,
    String? timeTo,
  ) {
    if (dateFrom == null || dateFrom.isEmpty) return '';
    final period = PosReportPeriod(
      preset: PosReportPreset.custom,
      from: _reportDay(dateFrom),
      to: _reportDay((dateTo == null || dateTo.isEmpty) ? dateFrom : dateTo),
      timeFrom: timeFrom,
      timeTo: timeTo,
    );
    return period.printsForLabel;
  }

  static DateTime _reportDay(String value) {
    final parts = value.split('-');
    if (parts.length < 3) return DateTime.now();
    return DateTime(
      int.tryParse(parts[0]) ?? 1,
      int.tryParse(parts[1]) ?? 1,
      int.tryParse(parts[2]) ?? 1,
    );
  }

  /// Type codes for the existing thermal-print endpoint. The other reports
  /// send one code. Staff and voids try the code on the card first, then the
  /// names this API uses when that code is rejected.
  static List<String> _thermalReportTypeAttempts(String type) {
    return switch (type) {
      'staff' => const ['staff', 'staff_wise', 'staff_sales'],
      'voids' => const ['voids', 'voids_and_cancellations', 'cancellations'],
      // The same thermal-print endpoint. Shift is tried first; the other
      // names are only used when the server rejects that type code.
      'shift' => const ['shift', 'shift_summary', 'shift_report'],
      _ => [type],
    };
  }

  static Map<String, dynamic>? _jsonObject(String raw) {
    if (raw.isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) return decoded;
      if (decoded is Map) return Map<String, dynamic>.from(decoded);
      if (decoded is List) return {'data': decoded};
    } on FormatException {
      return null;
    }
    return null;
  }

  /// A staff or voids reply may be a map of commands or a list of rows.
  /// A list must not be cast to a map — that is the type error on these two.
  static Map<String, dynamic> _thermalReportDocument(
    Map<String, dynamic>? body,
  ) {
    final payload = body?['data'] ?? body;
    if (payload is Map) return Map<String, dynamic>.from(payload);
    if (payload is List) {
      if (_listIsPrintCommands(payload)) return {'commands': payload};
      return {'rows': payload};
    }
    return const {};
  }

  static bool _listIsPrintCommands(List<dynamic> rows) {
    if (rows.isEmpty) return false;
    const commandTypes = {
      'init',
      'text',
      'row',
      'divider',
      'separator',
      'columns',
      'cut',
      'feed',
      'feedline',
      'space',
      'blank',
    };
    for (final row in rows) {
      if (row is! Map) return false;
      final type = row['type']?.toString().toLowerCase() ?? '';
      if (!commandTypes.contains(type)) return false;
    }
    return true;
  }

  static String _thermalReportError(Map<String, dynamic>? body, int status) {
    final fromErrors = _firstText(body?['errors'], preferredKey: 'type');
    if (fromErrors != null) return fromErrors;
    final message = body?['message'];
    if (message is String && message.trim().isNotEmpty) return message.trim();
    final fromMessage = _firstText(message, preferredKey: 'type');
    if (fromMessage != null) return fromMessage;
    return 'Failed to fetch report ($status)';
  }

  static String? _firstText(Object? value, {String? preferredKey}) {
    if (value is String) {
      final text = value.trim();
      return text.isEmpty ? null : text;
    }
    if (value is List) {
      for (final entry in value) {
        final text = _firstText(entry);
        if (text != null) return text;
      }
      return null;
    }
    if (value is Map) {
      if (preferredKey != null && value.containsKey(preferredKey)) {
        final preferred = _firstText(value[preferredKey]);
        if (preferred != null) return preferred;
      }
      for (final entry in value.values) {
        final text = _firstText(entry);
        if (text != null) return text;
      }
    }
    return null;
  }

  static Future<List<int>> _buildReceiptBytesFromServer({
    required PosSession session,
    required String serverUrl,
    required int orderId,
  }) async {
    try {
      final data = await PosApi().fetchReceipt(session, orderId: orderId);
      return _bytesFromOnlinePayload(data);
    } on PosApiException catch (error) {
      if (error.isPrintingDisabled) {
        throw PrintSkipped(error.message);
      }
      rethrow;
    }
  }

  /// Staff and voids replies sometimes arrive as rows instead of print commands.
  /// Turn those rows into the same text commands the other reports already print.
  static List<Map<String, dynamic>> _slipCommandsForReport(
    Map<String, dynamic> data,
    String type,
  ) {
    final document = data['document'] is Map
        ? Map<String, dynamic>.from(data['document'] as Map)
        : data;
    final rows = _reportRows(document);
    if (rows.isEmpty) return const [];

    final title = _reportText(
      document['title'] ?? data['title'],
      fallback: type == 'staff' ? 'STAFF' : 'VOIDS & CANCELLATIONS',
    ).toUpperCase();
    final commands = <Map<String, dynamic>>[
      {'type': 'init'},
      {'type': 'text', 'text': title, 'align': 'center', 'style': 'bold'},
      {'type': 'divider'},
    ];
    for (final row in rows) {
      final left = _reportText(
        row['name'] ??
            row['staff_name'] ??
            row['staff'] ??
            row['order_number'] ??
            row['order_no'] ??
            row['description'] ??
            row['label'],
      );
      final right = _reportText(
        row['amount'] ??
            row['total'] ??
            row['sales'] ??
            row['revenue'] ??
            row['lost_revenue'] ??
            row['value'],
      );
      if (left.isEmpty && right.isEmpty) continue;
      commands.add({
        'type': 'row',
        'left': left,
        'right': right,
        'style': 'bold',
      });
      final detail = _reportText(
        row['reason'] ?? row['cancel_reason'] ?? row['status'] ?? row['orders'],
      );
      if (detail.isNotEmpty && detail != left && detail != right) {
        commands.add({'type': 'text', 'text': detail});
      }
    }
    commands.addAll([
      {'type': 'feed', 'lines': 2},
      {'type': 'cut'},
    ]);
    return commands.length > 4 ? commands : const [];
  }

  static List<Map<String, dynamic>> _reportRows(Map<String, dynamic> source) {
    for (final key in const [
      'rows',
      'lines',
      'staff',
      'voids',
      'orders',
      'items',
    ]) {
      final raw = source[key];
      if (raw is List && raw.isNotEmpty) {
        return raw
            .whereType<Map>()
            .map((row) => Map<String, dynamic>.from(row))
            .toList();
      }
    }
    return const [];
  }

  static String _reportText(Object? value, {String fallback = ''}) {
    final text = value?.toString().trim() ?? '';
    return text.isEmpty ? fallback : text;
  }

  static Future<List<int>> _buildOfflineReceiptBytes({
    required PosBootstrap bootstrap,
    required PendingOrder order,
  }) async {
    return OfflineReceiptBuilder.buildBytes(bootstrap: bootstrap, order: order);
  }

  static Future<List<Printer>> _fetchPrinters(
    ConnectionType type, {
    Duration timeout = const Duration(seconds: 4),
    bool androidUsesFineLocation = false,
    bool Function(List<Printer> devices)? earlyComplete,
  }) async {
    final completer = Completer<List<Printer>>();
    StreamSubscription<List<Printer>>? subscription;
    var latest = <Printer>[];

    subscription = _thermal.devicesStream.listen((devices) {
      latest = devices
          .where((device) => device.connectionType == type)
          .toList();
      if (completer.isCompleted) return;

      if (type == ConnectionType.USB && latest.isNotEmpty) {
        completer.complete(List<Printer>.from(latest));
        return;
      }

      if (earlyComplete != null && earlyComplete(latest)) {
        completer.complete(List<Printer>.from(latest));
      }
    });

    try {
      if (type == ConnectionType.BLE) {
        await ensureBluetoothPermissions();
        try {
          await _thermal.turnOnBluetooth();
        } catch (_) {
          // User may decline; scan can still find already-on adapters.
        }
      }

      await _thermal.getPrinters(
        connectionTypes: [type],
        refreshDuration: type == ConnectionType.BLE
            ? const Duration(seconds: 8)
            : const Duration(seconds: 1),
        androidUsesFineLocation: androidUsesFineLocation,
      );

      if (type == ConnectionType.BLE && earlyComplete == null) {
        const slice = Duration(milliseconds: 250);
        var elapsed = Duration.zero;
        while (elapsed < timeout && !completer.isCompleted) {
          await Future<void>.delayed(slice);
          elapsed += slice;
          if (latest.isNotEmpty && elapsed >= const Duration(seconds: 3)) {
            break;
          }
        }
        return List<Printer>.from(latest);
      }

      return await completer.future.timeout(timeout, onTimeout: () => latest);
    } finally {
      await subscription.cancel();
      await _releasePrinterDiscovery(type);
    }
  }

  /// One paper-end read at connect time. [PrinterPaperSensor.unknown] means
  /// this printer did not report a roll sensor — that is not a paper-out error.
  static Future<PrinterPaperSensor> readPaperSensor(
    UsbPrinterConfig config,
  ) async {
    try {
      switch (config.connection) {
        case PosPrinterConnection.smartpos:
          if (!Platform.isAndroid) return PrinterPaperSensor.unknown;
          final status =
              (await _smartPosChannel.invokeMethod<String>(
                        'getPrinterStatus',
                      ) ??
                      '')
                  .trim()
                  .toLowerCase();
          return switch (status) {
            'ready' || 'printing' => PrinterPaperSensor.present,
            'paperout' => PrinterPaperSensor.empty,
            _ => PrinterPaperSensor.unknown,
          };
        case PosPrinterConnection.network:
          final host = (config.host ?? '').trim();
          if (host.isEmpty) return PrinterPaperSensor.unknown;
          return NetworkPrinter.readPaperSensor(host, config.port);
        case PosPrinterConnection.usb:
          if (!Platform.isAndroid) return PrinterPaperSensor.unknown;
          return _androidUsbPaperSensor(config.address);
        case PosPrinterConnection.bluetooth:
          return _withBluetooth(() async {
            final printer = _bluetoothPrinterFromConfig(config);
            if (printer == null ||
                !await PrinterManager.instance
                    .isConnected(printer)
                    .timeout(const Duration(seconds: 2))) {
              return PrinterPaperSensor.unknown;
            }
            return _bluetoothPaperSensor(
              await _prepareBluetoothServices(printer),
            );
          });
      }
    } on Object {
      return PrinterPaperSensor.unknown;
    }
  }

  /// USB printer-class paper-empty bit. Unknown replies do not mean empty.
  static Future<PrinterPaperSensor> _androidUsbPaperSensor(
    String address,
  ) async {
    final parts = address.split(':');
    if (parts.length != 2 ||
        parts[0].trim().isEmpty ||
        parts[1].trim().isEmpty) {
      return PrinterPaperSensor.unknown;
    }
    try {
      final status = await _smartPosChannel
          .invokeMethod<int>('getUsbPaperStatus', {
            'vendorId': parts[0].trim(),
            'productId': parts[1].trim(),
          })
          .timeout(const Duration(seconds: 2));
      if (status == null) return PrinterPaperSensor.unknown;
      return decodeUsbPortPaperSensor(status);
    } on Object {
      return PrinterPaperSensor.unknown;
    }
  }

  static String _printerAddress(Printer printer) {
    final address = printer.address?.trim();
    if (address != null &&
        address.isNotEmpty &&
        address != 'N/A' &&
        printer.connectionType == ConnectionType.BLE) {
      return address;
    }

    final vendorId = printer.vendorId?.trim() ?? '';
    final productId = printer.productId?.trim() ?? '';
    if (vendorId.isNotEmpty &&
        vendorId != 'N/A' &&
        productId.isNotEmpty &&
        productId != 'N/A') {
      return '$vendorId:$productId';
    }

    if (address != null && address.isNotEmpty && address != 'N/A') {
      return address;
    }

    if (productId.isNotEmpty && productId != 'N/A') {
      return productId;
    }

    return vendorId;
  }

  static Future<Printer?> _resolveSavedPrinter() async {
    final config = await UsbPrinterStorage.load();
    if (config == null) {
      return null;
    }

    if (Platform.isWindows && config.connection == PosPrinterConnection.usb) {
      final printer = Printer(
        name: config.name,
        address: config.name,
        connectionType: ConnectionType.USB,
      );
      _lastResolvedPrinter = printer;
      return printer;
    }

    if (config.connection == PosPrinterConnection.smartpos ||
        config.connection == PosPrinterConnection.network) {
      return null;
    }

    final type = config.connection == PosPrinterConnection.bluetooth
        ? ConnectionType.BLE
        : ConnectionType.USB;

    final printers = await _fetchPrinters(
      type,
      timeout: type == ConnectionType.BLE
          ? const Duration(seconds: 8)
          : const Duration(seconds: 4),
      androidUsesFineLocation: false,
      earlyComplete: (devices) =>
          devices.any((p) => _matchesSavedPrinter(p, config)),
    );
    if (printers.isEmpty) return null;

    for (final printer in printers) {
      if (_matchesSavedPrinter(printer, config)) {
        _lastResolvedPrinter = printer;
        return printer;
      }
    }

    for (final printer in printers) {
      if (printer.name == config.name) {
        _lastResolvedPrinter = printer;
        return printer;
      }
    }

    // Never fall back to another printer.
    return null;
  }

  /// Match saved config to a live device (supports legacy address = vendorId only).
  static bool _matchesSavedPrinter(Printer printer, UsbPrinterConfig config) {
    final expectedType = config.connection == PosPrinterConnection.bluetooth
        ? ConnectionType.BLE
        : ConnectionType.USB;
    if (printer.connectionType != null &&
        printer.connectionType != expectedType) {
      return false;
    }

    final saved = config.address.trim();
    final current = _printerAddress(printer);

    // Bluetooth: address (MAC / device id) is the reliable key.
    if (config.connection == PosPrinterConnection.bluetooth) {
      if (saved.isNotEmpty && current.toLowerCase() == saved.toLowerCase()) {
        return true;
      }
      return printer.name == config.name &&
          (saved.isEmpty || current.toLowerCase() == saved.toLowerCase());
    }

    if (printer.name != config.name) {
      return false;
    }

    if (saved.isEmpty) {
      return true;
    }

    if (current == saved) {
      return true;
    }

    final vendorId = printer.vendorId?.trim() ?? '';
    final productId = printer.productId?.trim() ?? '';
    if (saved == vendorId || saved == productId) {
      return true;
    }

    if (saved.contains(':')) {
      final parts = saved.split(':');
      if (parts.length == 2 && parts[0] == vendorId && parts[1] == productId) {
        return true;
      }
    }

    return false;
  }
}
