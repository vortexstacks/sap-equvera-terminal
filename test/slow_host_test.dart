import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sap_terminal/applog.dart';
import 'package:sap_terminal/keymap.dart';
import 'package:sap_terminal/models.dart';
import 'package:sap_terminal/session.dart';

/// A host like the client's: answers every key about 900 ms late.
class _SlowHost {
  _SlowHost(this.delay);
  final Duration delay;
  late ServerSocket server;
  int tabs = 0, backTabs = 0, lefts = 0, rights = 0;
  int row = 4; // 1-based row of the focused field
  int col = 1;
  Socket? client;

  static const _screen = '\x1b[2J\x1b[3;1HProcess Order\x1b[4;1H\x1b[7m          \x1b[0m'
      '\x1b[7;1HPhase\x1b[8;1H\x1b[7m          \x1b[0m';

  void _place() => client?.write('\x1b[$row;${col}H');

  Future<void> start() async {
    server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((c) {
      client = c;
      c.write('$_screen\x1b[$row;${col}H');
      c.listen((data) {
        final s = String.fromCharCodes(data);
        for (var i = 0; i < s.length; i++) {
          if (s[i] == '\t') {
            tabs++;
            Timer(delay, () {
              row = row == 4 ? 8 : 4;
              col = 1;
              _place();
            });
          } else if (s.startsWith('\x1b[Z', i)) {
            backTabs++;
            i += 2;
            Timer(delay, () {
              row = row == 4 ? 8 : 4;
              col = 1;
              _place();
            });
          }
        }
      });
    });
  }

  ConnectionConfig get config => ConnectionConfig(
        host: '127.0.0.1',
        port: server.port,
        protocol: Protocol.tcp,
        touchMode: TouchMode.smart,
      );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  SharedPreferences.setMockInitialValues({});

  test('slow host: one tap sends exactly one Tab and lands in the right field', () async {
    AppLog.instance.clear();
    final host = _SlowHost(const Duration(milliseconds: 900));
    await host.start();
    final s = TerminalSession(host.config);
    await s.connect();
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(s.emu.cy, 3);

    s.handleTap(2, 7); // the "Phase" field, 0-based row 7
    await Future<void>.delayed(const Duration(seconds: 6));

    expect(host.tabs, 1, reason: 'a late reply must not trigger extra keys');
    expect(host.backTabs, 0);
    expect(s.emu.cy, 7);
    await s.disconnect();
    s.dispose();
    await host.server.close();
  }, timeout: const Timeout(Duration(seconds: 30)));

  test('F-key with no reaction is logged with a before/after snapshot and a hint', () async {
    AppLog.instance.clear();
    final host = _SlowHost(const Duration(milliseconds: 50));
    await host.start();
    final s = TerminalSession(host.config);
    int? ignored;
    s.onFKeyIgnored = (n) => ignored = n;
    await s.connect();
    await Future<void>.delayed(const Duration(milliseconds: 300));

    s.sendKey(TermKey.f7);
    await Future<void>.delayed(const Duration(seconds: 4));

    expect(ignored, 7);
    expect(s.lastSent, contains('F7'));
    expect(AppLog.instance.snapshots, hasLength(1));
    final snap = AppLog.instance.snapshots.single;
    expect(snap, contains('F7'));
    expect(snap, contains('1B 5B 31 38 7E'));
    expect(snap, contains('-> none'));
    expect(snap, contains('BEFORE'));
    expect(snap, contains('AFTER'));
    final log = s.exportLog();
    expect(log, contains('F-key snapshots'));
    expect(log, contains('Process Order'));

    // probing leaves the saved code alone; saving changes only that key
    await s.setFKeyCode(7, [0x1B, 0x5B, 0x53]);
    expect(KeyMap.bytes(TermKey.f7, TermType.vt220, overrides: s.overrides), [0x1B, 0x5B, 0x53]);
    expect(KeyMap.bytes(TermKey.f6, TermType.vt220, overrides: s.overrides), isNot([0x1B, 0x5B, 0x53]));
    await s.disconnect();
    s.dispose();
    await host.server.close();
  }, timeout: const Timeout(Duration(seconds: 30)));

  test('F-key candidates list every distinct known code once', () {
    final c7 = KeyMap.candidates(7).map((e) => e.bytes).toList();
    expect(c7, containsAll([
      [0x1B, 0x5B, 0x31, 0x38, 0x7E], // xterm / VT220 / Linux
      [0x1B, 0x5B, 0x31, 0x39, 0x7E], // VT220 keys shifted (SAP F7 on VT220 F8)
      [0x1B, 0x4F, 0x56], // SS3 (ESC O V)
      [0x1B, 0x5B, 0x53], // SCO
      [0x1B, 0x37], // Esc + 7
    ]));
    expect(c7.length, 5);
    expect(KeyMap.candidates(2).length, 5);
  });
}
