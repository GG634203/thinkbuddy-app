/// One relay ticket, bound to exactly one `(deviceId, role)` pair.
///
/// The relay signs these itself (Ed25519 JWT) and treats the refresh token as a
/// 90-day plaintext secret — rotating it is detected as theft and kills the
/// whole family, which is why refresh must be single-flight (see
/// `RelayTokenClient`).
///
/// Field names stay snake_case on the wire (`access_token`, `expires_in`, …);
/// this class is the only place that translation happens.
class RelayTicket {
  RelayTicket({
    required this.deviceId,
    required this.role,
    required this.accessToken,
    required this.refreshToken,
    required this.accessExpiresAt,
    required this.refreshExpiresAt,
    this.accountId = '',
  });

  /// The device this ticket is scoped to: the phone's own id for pairing, the
  /// desktop's id for `/ws/phone`.
  final String deviceId;

  /// `phone` here; the desktop shell uses `desktop`.
  final String role;

  final String accessToken;

  /// 90-day plaintext. Never log, never send anywhere but `/relay/token`.
  final String refreshToken;

  final DateTime accessExpiresAt;
  final DateTime refreshExpiresAt;
  final String accountId;

  /// Access tokens live 300s, so reconnect must renew slightly early instead of
  /// discovering expiry as a `401` mid-handshake.
  static const Duration refreshLeeway = Duration(seconds: 30);

  bool needsRefresh(DateTime now, {Duration leeway = refreshLeeway}) =>
      !now.add(leeway).isBefore(accessExpiresAt);

  bool get refreshExpired => !DateTime.now().isBefore(refreshExpiresAt);

  /// Diagnostics-safe projection: never include the tokens themselves.
  @override
  String toString() =>
      'RelayTicket(deviceId: $deviceId, role: $role, accountId: $accountId, '
      'accessExpiresAt: ${accessExpiresAt.toIso8601String()})';

  Map<String, Object?> toJson() => <String, Object?>{
    'device_id': deviceId,
    'role': role,
    'access_token': accessToken,
    'refresh_token': refreshToken,
    'access_expires_at': accessExpiresAt.millisecondsSinceEpoch,
    'refresh_expires_at': refreshExpiresAt.millisecondsSinceEpoch,
    'account_id': accountId,
  };

  static RelayTicket? fromJson(Map<String, Object?> json) {
    final access = json['access_token'];
    final refresh = json['refresh_token'];
    final deviceId = json['device_id'];
    if (access is! String || refresh is! String || deviceId is! String) {
      return null;
    }
    final accessExpires = json['access_expires_at'];
    final refreshExpires = json['refresh_expires_at'];
    return RelayTicket(
      deviceId: deviceId,
      role: json['role'] is String ? json['role'] as String : 'phone',
      accessToken: access,
      refreshToken: refresh,
      accessExpiresAt: accessExpires is int
          ? DateTime.fromMillisecondsSinceEpoch(accessExpires)
          : DateTime.fromMillisecondsSinceEpoch(0),
      refreshExpiresAt: refreshExpires is int
          ? DateTime.fromMillisecondsSinceEpoch(refreshExpires)
          : DateTime.fromMillisecondsSinceEpoch(0),
      accountId: json['account_id'] is String
          ? json['account_id'] as String
          : '',
    );
  }
}
