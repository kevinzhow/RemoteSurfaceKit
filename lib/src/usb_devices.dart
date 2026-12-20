/// Local USB devices as the host form and the agent see them.
///
/// The list itself comes from the native bridge, which the host pages must not
/// import (it drags `dart:ffi` into the previewer). The app installs a
/// [usbDeviceLister] at startup on platforms that have one; a page that finds
/// none shows the plain text field only.
library;

class UsbInterfaceInfo {
  const UsbInterfaceInfo({required this.interfaceClass, required this.driver});

  /// Two hex digits, as sysfs reports `bInterfaceClass`.
  final String interfaceClass;

  /// The kernel driver bound to it, empty when none is.
  final String driver;
}

class UsbDeviceInfo {
  const UsbDeviceInfo({
    required this.vendorId,
    required this.productId,
    this.path = '',
    this.bus = 0,
    this.address = 0,
    this.speed = 0,
    this.usbVersion = '',
    this.deviceClass = '',
    this.manufacturer = '',
    this.product = '',
    this.hub = false,
    this.mounted = false,
    this.accessible = true,
    this.interfaces = const [],
  });

  final String vendorId,
      productId,
      path,
      usbVersion,
      deviceClass,
      manufacturer,
      product;
  final int bus, address, speed;
  final bool hub, mounted;

  /// Whether this user may open the device node; libusb needs that to offer
  /// the device at all, and a plain user usually needs a udev rule for it.
  final bool accessible;
  final List<UsbInterfaceInfo> interfaces;

  /// The `vid:pid` form the session settings and the bridge use.
  String get id => '${vendorId.toLowerCase()}:${productId.toLowerCase()}';

  String get displayName {
    final name = product.trim().isNotEmpty
        ? product.trim()
        : manufacturer.trim().isNotEmpty
        ? manufacturer.trim()
        : 'USB device';
    return manufacturer.trim().isNotEmpty &&
            product.trim().isNotEmpty &&
            !product.toLowerCase().contains(manufacturer.trim().toLowerCase())
        ? '${manufacturer.trim()} $name'
        : name;
  }

  String get speedLabel => switch (speed) {
    >= 10000 => 'USB 3.2',
    >= 5000 => 'USB 3',
    480 => 'USB 2 high speed',
    12 => 'full speed',
    1 || 2 => 'low speed',
    _ => '',
  };

  /// Why taking this device away from this machine deserves a second look:
  /// null when nothing about it stands out.
  String? get caution {
    if (hub) return 'a hub; redirect the devices behind it instead';
    if (!accessible) {
      return 'not accessible to this user; a udev rule granting access is needed';
    }
    if (mounted) return 'storage mounted here; unmount it first';
    final classes = interfaces
        .map((i) => i.interfaceClass.toLowerCase())
        .toSet();
    final drivers = interfaces.map((i) => i.driver.toLowerCase()).toSet();
    if (classes.contains('03')) {
      return 'a keyboard, mouse or other input device';
    }
    if (classes.contains('e0') || drivers.contains('btusb')) {
      return 'a wireless or Bluetooth adapter';
    }
    if (classes.contains('02') ||
        drivers.any(
          (d) =>
              d.contains('cdc') ||
              d.contains('net') ||
              d.startsWith('r8') ||
              d.startsWith('ax'),
        )) {
      return 'a network adapter; the connection may run through it';
    }
    return null;
  }

  factory UsbDeviceInfo.fromJson(Map<String, Object?> json) => UsbDeviceInfo(
    vendorId: '${json['vendorId'] ?? ''}',
    productId: '${json['productId'] ?? ''}',
    path: '${json['path'] ?? ''}',
    bus: (json['bus'] as num?)?.toInt() ?? 0,
    address: (json['address'] as num?)?.toInt() ?? 0,
    speed: (json['speed'] as num?)?.toInt() ?? 0,
    usbVersion: '${json['usbVersion'] ?? ''}',
    deviceClass: '${json['deviceClass'] ?? ''}',
    manufacturer: '${json['manufacturer'] ?? ''}',
    product: '${json['product'] ?? ''}',
    hub: json['hub'] == true,
    mounted: json['mounted'] == true,
    accessible: json['accessible'] != false,
    interfaces: [
      for (final item in (json['interfaces'] as List?) ?? const [])
        if (item is Map)
          UsbInterfaceInfo(
            interfaceClass: '${item['class'] ?? ''}',
            driver: '${item['driver'] ?? ''}',
          ),
    ],
  );

  Map<String, Object?> toJson() => {
    'vendorId': vendorId,
    'productId': productId,
    'id': id,
    'name': displayName,
    'path': path,
    'bus': bus,
    'address': address,
    'speed': speed,
    'usbVersion': usbVersion,
    'deviceClass': deviceClass,
    'manufacturer': manufacturer,
    'product': product,
    'hub': hub,
    'mounted': mounted,
    'accessible': accessible,
    'caution': caution,
    'interfaces': [
      for (final i in interfaces)
        {'class': i.interfaceClass, 'driver': i.driver},
    ],
  };
}

typedef UsbDeviceLister = Future<List<UsbDeviceInfo>> Function();

/// Installed by the app where the bridge can enumerate devices; null in the
/// previewer and on platforms without it.
UsbDeviceLister? usbDeviceLister;

/// Whether this build's bridge carries the USB redirection channel. Set once
/// at startup from the bridge; the host form shows its USB section only then.
bool usbRedirectionAvailable = false;
