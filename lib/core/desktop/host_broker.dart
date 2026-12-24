import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:fl_clash/common/print.dart';
import 'package:fl_clash/enum/enum.dart';

import 'launcher.dart';
import 'model.dart';

/// Environment variables injected by `FlClashHost` (the macOS lightweight menu
/// bar host) when spawning the Flutter UI panel as a detachable child process.
const _hostSocketEnv = 'FLCLASH_LITE_HOST_SOCK';
const _closeDetachEnv = 'FLCLASH_LITE_CLOSE_DETACH';

/// Lightweight Unix-socket control client talking to `FlClashHost`.
///
/// Protocol: newline-delimited JSON request -> single-line JSON response on a
/// short-lived Unix domain socket connection.
final class HostBrokerClient {
  HostBrokerClient._(this.socketPath);

  static HostBrokerClient? _instance;

  static String? get _configuredSocket {
    final path = Platform.environment[_hostSocketEnv];
    if (path == null || path.isEmpty) {
      return null;
    }
    return path;
  }

  static bool get isEnabled => Platform.isMacOS && _configuredSocket != null;

  static bool get closeDetachesImmediately =>
      isEnabled && Platform.environment[_closeDetachEnv] == '1';

  static HostBrokerClient get instance {
    final existing = _instance;
    if (existing != null) {
      return existing;
    }
    final path = _configuredSocket;
    if (path == null) {
      throw StateError('$_hostSocketEnv is not set');
    }
    return _instance = HostBrokerClient._(path);
  }

  final String socketPath;

  Future<Map<String, Object?>> _request(
    Map<String, Object?> payload, {
    Duration timeout = const Duration(seconds: 10),
  }) async {
    final address = InternetAddress(socketPath, type: InternetAddressType.unix);
    final socket = await Socket.connect(address, 0, timeout: timeout);
    try {
      socket.write('${jsonEncode(payload)}\n');
      await socket.flush();
      final line = await utf8.decoder
          .bind(socket)
          .transform(const LineSplitter())
          .first
          .timeout(timeout);
      final decoded = jsonDecode(line);
      if (decoded is! Map<String, dynamic>) {
        throw const FormatException('Host broker reply is not a JSON object');
      }
      if (decoded['ok'] != true) {
        final message = decoded['error']?.toString() ?? 'unknown host error';
        throw StateError('Host broker rejected ${payload['cmd']}: $message');
      }
      return decoded;
    } finally {
      socket.destroy();
    }
  }

  Future<int> attach({
    required String address,
    required String sessionId,
  }) async {
    final reply = await _request({
      'cmd': 'attach',
      'address': address,
      'sessionId': sessionId,
    });
    return (reply['corePid'] as num?)?.toInt() ?? 0;
  }

  Future<void> detach() async {
    try {
      await _request({'cmd': 'detach'}, timeout: const Duration(seconds: 2));
    } catch (error) {
      commonPrint.log(
        'Host broker detach failed: $error',
        logLevel: LogLevel.warning,
      );
    }
  }

  Future<void> restartCore() async {
    await _request(
      {'cmd': 'restartCore'},
      timeout: const Duration(seconds: 15),
    );
  }

  Future<void> notifyWindowVisible(bool visible) async {
    try {
      await _request(
        {'cmd': 'windowVisibility', 'visible': visible},
        timeout: const Duration(seconds: 2),
      );
    } catch (error) {
      commonPrint.log(
        'Host broker windowVisibility($visible) failed: $error',
        logLevel: LogLevel.warning,
      );
    }
  }

  Future<String?> setSystemProxy({
    required bool enabled,
    int port = 0,
    List<String> bypassDomain = const [],
    String? pacScript,
  }) async {
    try {
      await _request({
        'cmd': 'setSystemProxy',
        'enabled': enabled,
        'port': port,
        'bypassDomain': bypassDomain,
        'pacScript': ?pacScript,
      });
      return null;
    } catch (error) {
      return error.toString();
    }
  }
}

/// Asks `FlClashHost` to dial back into the Flutter process's `IpcServer` and
/// bridge JSON-RPC frames onto the persistent `FlClashCore` session.
final class HostBrokerLauncher implements CoreProcessLauncher {
  final HostBrokerClient _client;

  HostBrokerLauncher({HostBrokerClient? client})
    : _client = client ?? HostBrokerClient.instance;

  @override
  Future<CoreProcessLease> start({
    required String sessionId,
    required String address,
  }) async {
    final pid = await _client.attach(address: address, sessionId: sessionId);
    return HostBrokerLease(sessionId: sessionId, pid: pid, client: _client);
  }
}

/// Detaches the UI bridge without stopping the host-managed `FlClashCore`.
final class HostBrokerLease implements CoreProcessLease {
  @override
  final String sessionId;

  @override
  final int pid;

  final HostBrokerClient _client;

  HostBrokerLease({
    required this.sessionId,
    required this.pid,
    required HostBrokerClient client,
  }) : _client = client;

  @override
  CoreProcessOwner get owner => CoreProcessOwner.direct;

  @override
  Future<CoreProcessStopResult> stop(
    Duration timeout, {
    bool force = false,
  }) async {
    await _client.detach();
    return const CoreProcessStopResult(exitConfirmed: true);
  }
}
