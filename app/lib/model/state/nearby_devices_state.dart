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

  /// Devices discovered on a specific signaling channel, preserving that channel's
  /// exact [Device.signalingId] even when the same peer is present on multiple channels.
  /// If a device is also reachable on the local network, its LAN address is merged in.
  List<Device> publicDevicesForChannel(String channelConfigId) {
    final List<Device> result = [];
    for (final peerSet in signalingDevices.values) {
      Device? matched;
      for (final device in peerSet) {
        if (device.channels.whereType<SignalingChannel>().any((c) => c.channelConfigId == channelConfigId)) {
          matched = device;
          break;
        }
      }
      if (matched == null) {
        continue;
      }
      final lanMatch = devices[matched.fingerprint];
      final targetChannel = matched.channels.whereType<SignalingChannel>().firstWhere((c) => c.channelConfigId == channelConfigId);
      if (lanMatch != null) {
        result.add(
          Device(
            signalingId: matched.signalingId,
            ip: lanMatch.ip,
            version: matched.version,
            port: lanMatch.port,
            https: lanMatch.https,
            fingerprint: matched.fingerprint,
            alias: matched.alias,
            deviceModel: matched.deviceModel,
            deviceType: matched.deviceType,
            download: lanMatch.download,
            channels: [
              targetChannel,
              for (final ch in lanMatch.channels)
                if (ch != targetChannel) ch,
              for (final ch in matched.channels)
                if (ch != targetChannel && !lanMatch.channels.contains(ch)) ch,
            ],
          ),
        );
      } else {
        result.add(
          matched.copyWith(
            channels: [
              targetChannel,
              for (final ch in matched.channels)
                if (ch != targetChannel) ch,
            ],
          ),
        );
      }
    }
    return result;
  }

  /// Returns the live [Device.signalingId] for [fingerprint] on [channelConfigId], if present.
  String? signalingIdForChannel(String fingerprint, String channelConfigId) {
    final peerSet = signalingDevices[fingerprint];
    if (peerSet == null) {
      return null;
    }
    for (final device in peerSet) {
      if (device.signalingId != null && device.channels.whereType<SignalingChannel>().any((c) => c.channelConfigId == channelConfigId)) {
        return device.signalingId;
      }
    }
    return null;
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
