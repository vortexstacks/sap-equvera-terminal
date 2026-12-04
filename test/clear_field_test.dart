import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sap_terminal/applog.dart';
import 'package:sap_terminal/models.dart';
import 'package:sap_terminal/session.dart';

/// Two 10-char fields (rows 4 and 8, 1-based) holding "548" and "abc".
/// With [autoSkip] the host jumps to the other field after the last character.
class _FieldHost {
  _FieldHost({this.autoSkip = false, this.delay = Duration.zero});
  final bool autoSkip;
  final Duration delay;
  late ServerSocket server;
  final vals = [
    '548       '.split(''),
    'abc       '.split(''),
  ];
  int f = 0, off = 3;
  Socket? c;

  int get row => f == 0 ? 4 : 8;

  void _draw() {
    final b = StringBuffer('\x1b[2J');
    for (var i = 0; i < 2; i++) {
      b.write('\x1b[${i == 0 ? 3 : 7};1HField$i\x1b[${i == 0 ? 4 : 8};1H\x1b[7m${vals[i].join()}\x1b[0m');
    }
    b.write('\x1b[$row;${off + 1}H');
    c?.write(b.toString());
  }

  void _reply(String s) {
    if (delay == Duration.zero) {
      c?.write(s);
    } else {
      Timer(delay, () => c?.write(s));
    }
  }

  Future<void> start() async {
    server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((sock) {
      c = sock;
      _draw();
      sock.listen((data) {
        final s = String.fromCharCodes(data);
        var out = StringBuffer();
        for (var i = 0; i < s.length; i++) {
          if (s.startsWith('\x1b[D', i)) {
            if (off > 0) off--;
            i += 2;
          } else if (s.startsWith('\x1b[C', i)) {
            if (off < 9) off++;
            i += 2;
          } else if (s.startsWith('\x1b[Z', i)) {
            f = 1 - f;
            off = 0;
            i += 2;
          } else if (s[i] == ' ') {
            vals[f][off] = ' ';
            out.write('\x1b[$row;${off + 1}H ');
            if (off < 9) {
              off++;
            } else if (autoSkip) {
              f = 1 - f;
              off = 0;
            }
          }
        }
        out.write('\x1b[$row;${off + 1}H');
        _reply(out.toString());
      });
    });
  }

  ConnectionConfig get config =>
      ConnectionConfig(host: '127.0.0.1', port: server.port, protocol: Protocol.tcp);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  SharedPreferences.setMockInitialValues({});

  Future<void> run(_FieldHost h) async {
    AppLog.instance.clear();
    await h.start();
    final s = TerminalSession(h.config);
    await s.connect();
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(s.emu.cy, 3);
    expect(s.emu.cx, 3); // end of "548"
    final ok = await s.clearField();
    expect(ok, isTrue);
    expect(s.emu.rowText(3).substring(0, 10).trim(), isEmpty);
    expect(s.emu.cy, 3, reason: 'cursor must be back in the cleared field');
    expect(s.emu.cx, 0);
    expect(s.emu.rowText(7).substring(0, 3), 'abc', reason: 'other field untouched');
    expect(AppLog.instance.snapshots, isEmpty);
    await s.disconnect();
    s.dispose();
    await h.server.close();
  }

  test('clear field: blanks the field and returns to its start', () => run(_FieldHost()),
      timeout: const Timeout(Duration(seconds: 30)));

  test('clear field: host jumps to next field after the last char - comes back', () => run(_FieldHost(autoSkip: true)),
      timeout: const Timeout(Duration(seconds: 30)));

  test('clear field: slow host', () => run(_FieldHost(delay: const Duration(milliseconds: 700))),
      timeout: const Timeout(Duration(seconds: 40)));
}
