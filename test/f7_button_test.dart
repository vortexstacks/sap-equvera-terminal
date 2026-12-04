import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sap_terminal/applog.dart';
import 'package:sap_terminal/keymap.dart';
import 'package:sap_terminal/models.dart';
import 'package:sap_terminal/session.dart';

/// A host like the client's Georgia SoftWorks F7 screen (seen in the F7 logs):
///  - ESC[18~ (the app's default F7) is ignored, as on the real host;
///  - with [acceptCode] set, that code is SAP F7;
///  - Up / Down / Tab move the focus between the Matrl.No field and the
///    "[F7 TO Crt & Confirm]" button; Enter on the button confirms the TO.
class _F7Host {
  _F7Host({this.acceptCode, this.lateF7, this.redrawOnNav = false});

  final String? acceptCode;
  final Duration? lateF7; // ESC[18~ does confirm, but only after this delay
  final bool redrawOnNav; // the first nav key shows a different screen

  late ServerSocket server;
  Socket? c;
  int enters = 0, confirms = 0, ignoredF7 = 0, navKeys = 0;
  int focus = 0;
  bool done = false;

  static const _items = [(8, 10), (20, 3)]; // 1-based (row, col): field, F7 button

  String get _screen => '\x1b[2J\x1b[1;1H[F1 Save] [ F2 Clr]\x1b[2;1H[F3 Back]'
      '\x1b[4;1HMaterial A91155F\x1b[8;1HMatrl.No \x1b[0;30;47m          \x1b[0m'
      '\x1b[19;1H[F5 Detail]\x1b[20;1H [F7 TO Crt & Confirm]';

  void _place() => c?.write('\x1b[${_items[focus].$1};${_items[focus].$2}H');

  void showF7Screen() {
    done = false;
    focus = 0;
    c?.write(_screen);
    _place();
  }

  void _confirm() {
    confirms++;
    done = true;
    c?.write('\x1b[2J\x1b[2;1H[F3 Back]\x1b[6;1HTransfer Order No\x1b[7;1H0'
        '\x1b[9;1HMaterial Document No\x1b[10;1H0229817721\x1b[7;1H');
  }

  void _nav() {
    navKeys++;
    if (redrawOnNav && navKeys == 1) {
      c?.write('\x1b[3;1HError: batch locked\x1b[5;1HTry again later\x1b[6;1H(message from host)');
    }
    focus = (focus + 1) % _items.length;
    _place();
  }

  Future<void> start() async {
    server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((sock) {
      c = sock;
      showF7Screen();
      sock.listen((data) {
        final s = String.fromCharCodes(data);
        var i = 0;
        while (i < s.length) {
          if (acceptCode != null && s.startsWith(acceptCode!, i)) {
            if (!done) _confirm();
            i += acceptCode!.length;
          } else if (s.startsWith('\x1b[18~', i)) {
            ignoredF7++;
            if (lateF7 != null) Timer(lateF7!, () => done ? null : _confirm());
            i += 5;
          } else if (s.startsWith('\x1b[A', i) || s.startsWith('\x1b[B', i) || s.startsWith('\x1b[Z', i)) {
            _nav();
            i += 3;
          } else if (s[i] == '\t') {
            _nav();
            i++;
          } else if (s[i] == '\r') {
            enters++;
            if (focus == 1 && !done) {
              _confirm();
            } else {
              _nav();
            }
            i++;
          } else {
            i++;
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

  Future<TerminalSession> open(_F7Host host) async {
    AppLog.instance.clear();
    SharedPreferences.setMockInitialValues({}); // the chosen code set is persisted

    await host.start();
    final s = TerminalSession(host.config);
    await s.connect();
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(s.fkeyStyle, FKeyStyle.vt100, reason: 'default set: F7 = ESC [ 1 8 ~');
    return s;
  }

  Future<void> close(TerminalSession s, _F7Host host) async {
    await s.disconnect();
    s.dispose();
    await host.server.close();
  }

  int f7Row(TerminalSession s) =>
      [for (var r = 0; r < s.emu.rows; r++) r].firstWhere((r) => s.emu.rowText(r).contains('[F7 TO'));

  test('tap on [F7 ...]: code ignored -> cursor to the button + Enter confirms once', () async {
    final host = _F7Host();
    final s = await open(host);

    s.handleTap(8, f7Row(s));
    await Future<void>.delayed(const Duration(seconds: 7));

    expect(host.ignoredF7, 1, reason: 'the F7 code is tried first');
    expect(host.enters, 1);
    expect(host.confirms, 1);
    expect(s.emu.rowText(5), contains('Transfer Order No'));
    expect(s.lastSent, contains('pressed "[F7 TO Crt & Confirm]" with Enter'));
    expect(s.exportLog(), contains('F7 button+Enter  0D  -> changed'));

    // Next F7 on the same kind of screen (key bar, no tap position): straight to
    // the button, the ignored code is not sent again.
    host.showF7Screen();
    await Future<void>.delayed(const Duration(milliseconds: 300));
    await s.pressFKey(7);
    expect(host.ignoredF7, 1);
    expect(host.enters, 2);
    expect(host.confirms, 2);
    await close(s, host);
  }, timeout: const Timeout(Duration(seconds: 30)));

  test('key bar F7 (no tap) also falls back to the on-screen button', () async {
    final host = _F7Host();
    final s = await open(host);
    await s.pressFKey(7);
    expect(host.confirms, 1);
    expect(host.enters, 1);

    // The log header tells support which code was sent and what happened...
    host.showF7Screen();
    await Future<void>.delayed(const Duration(milliseconds: 300));
    await s.probeFKey(7, '\x1b[19~'.codeUnits, r'\e[19~');
    final head = s.exportLog().split('--- events')[0];
    expect(head, contains('F-key code set: vt100'));
    expect(head, contains('F7  1B 5B 31 38 7E   code IGNORED - used button+Enter'));
    expect(head, contains(RegExp(r'F7  1B 5B 31 39 7E\s+no reaction')));
    await close(s, host);
  }, timeout: const Timeout(Duration(seconds: 30)));

  test('once the right code set is chosen, F7 works by code and no Enter is sent', () async {
    final host = _F7Host(acceptCode: '\x1b[19~');
    final s = await open(host);
    await s.setFKeyStyle(FKeyStyle.decShift);
    await s.pressFKey(7);
    expect(host.confirms, 1);
    expect(host.enters, 0);
    expect(host.navKeys, 0);
    await close(s, host);
  }, timeout: const Timeout(Duration(seconds: 30)));

  test('a slow but valid F7 reply is not doubled by the fallback', () async {
    final host = _F7Host(lateF7: const Duration(milliseconds: 1500));
    final s = await open(host);
    await s.pressFKey(7);
    await Future<void>.delayed(const Duration(seconds: 2));
    expect(host.confirms, 1);
    expect(host.enters, 0, reason: 'host reacted within the wait: no fallback');
    await close(s, host);
  }, timeout: const Timeout(Duration(seconds: 30)));

  test('screen changes while moving to the button -> Enter is NOT sent', () async {
    final host = _F7Host(redrawOnNav: true);
    final s = await open(host);
    await s.pressFKey(7);
    expect(host.enters, 0);
    expect(host.confirms, 0);
    expect(s.exportLog(), contains('Enter NOT sent'));
    await close(s, host);
  }, timeout: const Timeout(Duration(seconds: 30)));

  test('new code sets: F1-F4 stay ESC O P..S; F7 differs', () {
    for (final st in [FKeyStyle.decShift, FKeyStyle.ss3]) {
      expect(KeyMap.defaults(TermKey.f1, TermType.vt220, style: st), '\x1bOP'.codeUnits);
      expect(KeyMap.defaults(TermKey.f4, TermType.vt220, style: st), '\x1bOS'.codeUnits);
    }
    expect(KeyMap.defaults(TermKey.f5, TermType.vt220, style: FKeyStyle.decShift), '\x1b[17~'.codeUnits);
    expect(KeyMap.defaults(TermKey.f7, TermType.vt220, style: FKeyStyle.decShift), '\x1b[19~'.codeUnits);
    expect(KeyMap.defaults(TermKey.f7, TermType.vt220, style: FKeyStyle.ss3), '\x1bOV'.codeUnits);
    expect(KeyMap.defaults(TermKey.f12, TermType.vt220, style: FKeyStyle.ss3), '\x1bO['.codeUnits);
    final c5 = KeyMap.candidates(5);
    expect(c5.first.bytes, '\x1b[15~'.codeUnits, reason: 'current code first');
    expect(c5.any((c) => c.styles.contains(FKeyStyle.decShift) && c.name.contains(r'\e[17~')), isTrue);
  });
}
