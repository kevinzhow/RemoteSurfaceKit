import 'dart:convert';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:path_provider/path_provider.dart';

import 'bindings.dart';
import 'usb_devices.dart';

/// The bridge's view of local USB devices, and the promise that a device
/// handed to a Host comes back to this machine's kernel.
///
/// FreeRDP detaches a redirected device's kernel driver and re-attaches it
/// when the session ends. A client that dies mid-session never gets to the
/// second half, and the device stays driverless until someone replugs it.
/// So every connection that redirects devices leaves a note on disk, the
/// note is settled when the session ends, and a note found at startup is
/// settled then: the bridge asks libusb to re-attach whatever is detached.
class UsbBridge {
  static RdpBindings get _b => RdpBindings.instance;

  static bool get available => _b.usbAvailable() != 0;
  static bool get audioAvailable => _b.audioAvailable() != 0;
  static bool get drivesAvailable => _b.drivesAvailable() != 0;

  static List<UsbDeviceInfo> listDevices() {
    final text = _b.usbListDevices();
    try {
      final json = jsonDecode(text.toDartString());
      return [
        for (final item in (json as List? ?? const []))
          if (item is Map<String, Object?>) UsbDeviceInfo.fromJson(item),
      ];
    } finally {
      _b.usbFree(text);
    }
  }

  /// Re-attaches kernel drivers for the listed devices; the count of
  /// interfaces given back, or -1 when this build cannot.
  static int reattach(String devices) {
    if (devices.isEmpty) return 0;
    final text = devices.toNativeUtf8();
    try {
      return _b.usbReattach(text);
    } finally {
      calloc.free(text);
    }
  }
}

class UsbRecovery {
  static Future<File> _note() async {
    final dir = await getApplicationSupportDirectory();
    return File('${dir.path}/usb-redirected');
  }

  /// A session is about to redirect [devices].
  static Future<void> mark(String devices) async {
    if (devices.isEmpty) return;
    try {
      final file = await _note();
      await file.writeAsString(devices, flush: true);
    } on FileSystemException {
      // A read-only data directory only loses the safety net, not the session.
    }
  }

  /// The session that redirected [devices] is over: make sure the devices
  /// are back, then forget the note.
  static Future<int> settle(String devices) async {
    var reattached = 0;
    if (devices.isNotEmpty) reattached = UsbBridge.reattach(devices);
    try {
      final file = await _note();
      if (await file.exists()) await file.delete();
    } on FileSystemException {
      // Nothing to forget.
    }
    return reattached;
  }

  /// At startup: settle whatever a previous run left behind. Returns the
  /// device list that was pending, empty when there was none.
  static Future<String> recover() async {
    try {
      final file = await _note();
      if (!await file.exists()) return '';
      final devices = (await file.readAsString()).trim();
      await settle(devices);
      return devices;
    } on FileSystemException {
      return '';
    }
  }
}
