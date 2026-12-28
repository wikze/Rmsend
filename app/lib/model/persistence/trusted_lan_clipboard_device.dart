/// A LAN device explicitly trusted by the user for channel-free clipboard sync.
///
/// Trust is bound strictly to the device's verified mTLS certificate [fingerprint]
/// (normalized to uppercase hex). Plain HTTP or unverified claims are never accepted.
class TrustedLanClipboardDevice {
  final String fingerprint;
  final String alias;
  final String? lastIp;
  final int? lastPort;

  TrustedLanClipboardDevice({
    required String fingerprint,
    required this.alias,
    this.lastIp,
    this.lastPort,
  }) : fingerprint = fingerprint.toUpperCase();

  TrustedLanClipboardDevice copyWith({
    String? fingerprint,
    String? alias,
    String? lastIp,
    int? lastPort,
  }) {
    return TrustedLanClipboardDevice(
      fingerprint: fingerprint ?? this.fingerprint,
      alias: alias ?? this.alias,
      lastIp: lastIp ?? this.lastIp,
      lastPort: lastPort ?? this.lastPort,
    );
  }

  Map<String, dynamic> toJson() => {
    'fingerprint': fingerprint,
    'alias': alias,
    if (lastIp != null) 'lastIp': lastIp,
    if (lastPort != null) 'lastPort': lastPort,
  };

  factory TrustedLanClipboardDevice.fromJson(Map<String, dynamic> json) {
    final fp = (json['fingerprint'] as String?)?.trim();
    if (fp == null || fp.isEmpty) {
      throw const FormatException('Missing fingerprint');
    }
    final alias = (json['alias'] as String?)?.trim();
    final lastIp = (json['lastIp'] as String?)?.trim();
    final portRaw = json['lastPort'];
    final lastPort = portRaw is num ? portRaw.toInt() : null;
    return TrustedLanClipboardDevice(
      fingerprint: fp,
      alias: (alias == null || alias.isEmpty) ? fp.substring(0, fp.length < 8 ? fp.length : 8) : alias,
      lastIp: (lastIp == null || lastIp.isEmpty) ? null : lastIp,
      lastPort: (lastPort != null && lastPort > 0) ? lastPort : null,
    );
  }

  @override
  bool operator ==(Object other) {
    return identical(this, other) || (other is TrustedLanClipboardDevice && other.fingerprint == fingerprint);
  }

  @override
  int get hashCode => fingerprint.hashCode;
}
