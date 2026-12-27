import 'package:dart_mappable/dart_mappable.dart';
import 'package:localsend_isolates/model/device.dart';

part 'nearby_devices_state.mapper.dart';

@MappableClass()
class NearbyDevicesState with NearbyDevicesStateMappable {
  final bool runningFavoriteScan;
  final Set<String> runningIps; // list of local ips
  final Map<String, Device> devices; // fingerprint -> device

  /// Devices that are discovered via signaling server.
  /// The key is the fingerprint of the device.
  /// We do not trust the fingerprint, so we allow multiple devices with the same fingerprint.
  final Map<String, Set<Device>> signalingDevices;

  const NearbyDevicesState({
    required this.runningFavoriteScan,
    required this.runningIps,
    required this.devices,
    required this.signalingDevices,
  });

  Map<String, Device> get allDevices {
    final Map<String, Device> allDevices = {};
    allDevices.addAll(devices);
    for (final devices in signalingDevices.values) {
      for (final device in devices) {
        final currentDevice = allDevices[device.fingerprint];
        if (currentDevice != null) {
          allDevices[device.fingerprint] = currentDevice.merge(device);
        } else {
          allDevices[device.fingerprint] = device;
        }
      }
    }
    return allDevices;
  }

  /// Devices discovered on the local network (direct HTTP/HTTPS).
  List<Device> get lanDevices => devices.values.toList();

  /// Devices discovered through signaling channels, merged by fingerprint.
  /// If a device is also reachable on the local network, its LAN address
  /// (`ip`, `port`, `https`) is merged in so callers can prefer LAN transfer.
  List<Device> get publicDevices {
    final Map<String, Device> merged = {};
    for (final peerSet in signalingDevices.values) {
      for (final device in peerSet) {
        final existing = merged[device.fingerprint];
        if (existing != null) {
          merged[device.fingerprint] = existing.merge(device);
        } else {
          final lanMatch = devices[device.fingerprint];
          merged[device.fingerprint] = lanMatch != null ? lanMatch.merge(device) : device;
        }
      }
    }
    return merged.values.toList();
  }
}

extension on Device {
  Device merge(Device other) {
    return Device(
      signalingId: signalingId ?? other.signalingId,
      ip: ip ?? other.ip,
      version: version,
      port: port,
      https: https,
      fingerprint: fingerprint,
      alias: alias,
      deviceModel: deviceModel,
      deviceType: deviceType,
      download: download,
      channels: [
        ...channels,
        for (final channel in other.channels)
          if (!channels.contains(channel)) channel,
      ],
    );
  }
}
