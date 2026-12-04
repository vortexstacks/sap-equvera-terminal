import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'dart:io' show Platform;

import 'applog.dart';
import 'emulator.dart';
import 'keymap.dart';
import 'models.dart';
import 'transport.dart';

enum SessionState { idle, connecting, connected, closed, error }

/// What the host did after an F-key: changed the screen, did nothing visible, or
/// typed the key codes into a field as text (= codes not recognised).
enum FKeyReaction { changed, none, typed }

/// Glue between transport, emulator and input handling.
class TerminalSession extends ChangeNotifier {
  TerminalSession(this.config) : emu = Emulator(cols: config.cols, rows: config.rows) {
    emu.deviceAttrs = config.termType == TermType.vt220 ? '\x1b[?62;1;2c' : '\x1b[?1;2c';
    emu.onReply = (b) => sendBytes(b, label: 'reply');
    emu.onUnhandled = AppLog.instance.sequence;
  }

  final ConnectionConfig config;
  final Emulator emu;

  Transport? _transport;
  StreamSubscription<String>? _sub;

  SessionState state = SessionState.idle;
  String? error;
  bool ctrlArmed = false;
  bool showBytes = true;
  String lastSent = '';
  Map<String, String> overrides = {};
  FKeyStyle fkeyStyle = FKeyStyle.vt100;
  late TouchMode touchMode = config.touchMode;

  Future<void> connect() async {
    state = SessionState.connecting;
    error = null;
    notifyListeners();
    overrides = await KeyOverrideStore.load(config.termType);
    fkeyStyle = await FKeyStyleStore.load();
    await _loadTextSize();
    AppLog.instance.add('CONN', 'connecting  ${_summary()}');
    try {
      final t = createTransport(config);
      _transport = t;
      await t.connect(config.cols, config.rows);
      final bytes = t.incoming.map((d) {
        AppLog.instance.rx(d);
        return d;
      });
      final Stream<String> text = config.utf8
          ? const Utf8Decoder(allowMalformed: true).bind(bytes)
          : const Latin1Decoder(allowInvalid: true).bind(bytes);
      _sub = text.listen(
        emu.write,
        onError: (Object e) => _fail(e.toString()),
        onDone: () {
          if (state == SessionState.connected) {
            AppLog.instance.add('CONN', 'host closed the connection');
            state = SessionState.closed;
            notifyListeners();
          }
        },
      );
      state = SessionState.connected;
      AppLog.instance.add('CONN', 'connected');
      notifyListeners();
    } catch (e) {
      _fail(e.toString());
    }
  }

  void _fail(String msg) {
    AppLog.instance.add('ERROR', msg);
    error = msg;
    state = SessionState.error;
    notifyListeners();
  }

  Future<void> setFKeyStyle(FKeyStyle st) async {
    fkeyStyle = st;
    _forgetFKeyLearning();
    AppLog.instance.add('KEYS', 'F-key codes set to ${fkeyStyleLabel(st)}');
    notifyListeners();
    await FKeyStyleStore.save(st);
  }

  Future<void> reloadOverrides() async {
    overrides = await KeyOverrideStore.load(config.termType);
    _forgetFKeyLearning();
    notifyListeners();
  }

  Future<void> disconnect() async {
    AppLog.instance.add('CONN', 'disconnect');
    await _sub?.cancel();
    _sub = null;
    await _transport?.close();
    _transport = null;
    if (state == SessionState.connected || state == SessionState.connecting) {
      state = SessionState.closed;
    }
    notifyListeners();
  }

  Future<void> reconnect() async {
    await disconnect();
    emu.reset();
    await connect();
  }

  @override
  void dispose() {
    _sub?.cancel();
    _transport?.close();
    emu.dispose();
    super.dispose();
  }

  // ------------------------------------------------------------- sending

  void sendBytes(List<int> bytes, {String? label, bool secret = false}) {
    if (state != SessionState.connected || bytes.isEmpty) return;
    _transport?.send(bytes);
    final shown = bytes.length > 24 ? bytes.sublist(0, 24) : bytes;
    AppLog.instance.add(
      'TX',
      secret
          ? 'typed text, ${bytes.length} bytes (not recorded)'
          : '${label ?? 'raw'}  ${hexBytes(shown)}${bytes.length > 24 ? ' ... (${bytes.length} bytes)' : ''}',
    );
    if (label != null) {
      lastSent = '$label  →  ${hexBytes(bytes)}';
      notifyListeners();
    }
  }

  void sendKey(TermKey k) {
    final bytes = KeyMap.bytes(
      k,
      config.termType,
      appCursor: emu.appCursor,
      backspaceDel: config.backspaceDel,
      overrides: overrides,
      style: fkeyStyle,
    );
    sendBytes(bytes, label: k.label);
    if (k.isFunction && state == SessionState.connected) {
      _watchReaction(k.label, bytes, notifyIgnored: k.index + 1);
    }
  }

  /// Called (once per key press) when the host did nothing visible after an
  /// F-key; the screen uses it to offer "Find F-key codes".
  void Function(int fkey)? onFKeyIgnored;

  /// Screen text with the cursor position, for the before/after snapshots.
  List<String> _rows() => [for (var r = 0; r < emu.rows; r++) emu.rowText(r)];

  String _snapText(List<String> rows, int cx, int cy, Set<int> changed) {
    final b = StringBuffer('cursor col=$cx row=$cy\n');
    for (var r = 0; r < rows.length; r++) {
      final t = rows[r].trimRight();
      if (t.isEmpty) continue;
      b.writeln('${changed.contains(r) ? '*' : ' '}${r.toString().padLeft(2, '0')}|$t');
    }
    return b.toString();
  }

  /// After an F-key, records what the host did and keeps a before/after copy of
  /// the screen in the log (rows that changed are starred). If the only change is
  /// extra characters in the field under the cursor, the host did not recognise
  /// the key codes and typed them as text (the "[13" problem) - say so.
  Future<FKeyReaction> _watchReaction(String label, List<int> sent, {int? notifyIgnored}) async {
    final before = _rows();
    final cx0 = emu.cx, cy0 = emu.cy;
    await _settle(wait: settlePatient);
    final after = _rows();
    final changed = <int>{
      for (var r = 0; r < emu.rows; r++)
        if (after[r] != before[r]) r,
    };
    final latency = lastLatencyMs;
    int ink(String t) => t.replaceAll(' ', '').length;
    FKeyReaction result;
    if (changed.isEmpty) {
      result = FKeyReaction.none;
      AppLog.instance.add('HOST', '$label: screen did not change (host answered ${latency == 0 ? 'nothing' : '${latency}ms'}, cursor $cx0,$cy0 -> ${emu.cx},${emu.cy})');
    } else if (changed.length == 1 && changed.first == cy0 && ink(after[cy0]) > ink(before[cy0])) {
      result = FKeyReaction.typed;
      AppLog.instance.add('HOST', '$label: host TYPED characters into the field - key codes not recognised');
    } else {
      result = FKeyReaction.changed;
      AppLog.instance.add('HOST', '$label: screen changed (${changed.length} rows, ${latency}ms)');
    }
    AppLog.instance.snapshot(
      '$label  ${hexBytes(sent)}  -> ${result.name}',
      'BEFORE  ${_snapText(before, cx0, cy0, changed)}AFTER   ${_snapText(after, emu.cx, emu.cy, changed)}',
    );
    if (notifyIgnored != null) _reportIgnored(label, sent, result, notifyIgnored);
    return result;
  }

  /// Tells the user (status bar + "Find code" hint) that F[n] had no effect.
  void _reportIgnored(String label, List<int> sent, FKeyReaction result, int n) {
    if (result == FKeyReaction.changed) return;
    lastSent = result == FKeyReaction.typed
        ? '$label not recognised by host - menu > Find F-key codes'
        : '$label: host did not react (sent ${hexBytes(sent)}) - fields missing? menu > Find F-key codes';
    notifyListeners();
    onFKeyIgnored?.call(n);
  }

  // ------------------------------------------------- F-key via its button

  /// F-keys whose code made the host react this session: never second-guessed.
  final Set<int> _fkeyCodeWorks = {};

  /// F-keys whose code the host ignored this session while their on-screen
  /// button worked with Enter: later presses go straight to the button.
  final Set<int> _fkeyViaButton = {};

  void _forgetFKeyLearning() {
    _fkeyCodeWorks.clear();
    _fkeyViaButton.clear();
  }

  /// Presses F[n] the way the user means it (key bar, hardware key, tapped label).
  ///
  /// Sends the F-key code first. If the host shows no reaction and the screen has
  /// an "[Fn ...]" button, does what is proven to work on the client's SAP RF host
  /// when a code is not mapped: moves the cursor onto that button and presses
  /// Enter. [row]/[col] locate the tapped label, if the key came from a tap.
  Future<void> pressFKey(int n, {int? row, int? col}) async {
    if (state != SessionState.connected) return;
    final k = TermKey.values[n - 1];
    final label = k.label;

    if (_fkeyViaButton.contains(n) && !_navBusy) {
      final b = _findFKeyButton(n, row: row, col: col);
      if (b != null) {
        AppLog.instance.add('KEYS', '$label: host ignored its code earlier - pressing the "${b.text}" button instead');
        final ok = await _pressFKeyButton(n, b, _rows());
        lastSent = ok ? '$label  →  "${b.text}" button + Enter' : '$label: could not reach the "${b.text}" button';
        notifyListeners();
        return;
      }
    }

    final bytes = KeyMap.bytes(
      k,
      config.termType,
      appCursor: emu.appCursor,
      backspaceDel: config.backspaceDel,
      overrides: overrides,
      style: fkeyStyle,
    );
    final before = _rows();
    sendBytes(bytes, label: label);
    final r = await _watchReaction(label, bytes);
    if (r == FKeyReaction.changed) {
      _fkeyCodeWorks.add(n);
      return;
    }
    if (r == FKeyReaction.none && !_fkeyCodeWorks.contains(n) && !_navBusy) {
      final b = _findFKeyButton(n, row: row, col: col);
      if (b != null) {
        AppLog.instance.add('KEYS', '$label: no reaction to ${hexBytes(bytes)} - trying the "${b.text}" button with Enter');
        if (await _pressFKeyButton(n, b, before)) {
          _fkeyViaButton.add(n);
          lastSent = '$label code ${hexBytes(bytes)} not recognised - pressed "${b.text}" with Enter instead';
          AppLog.instance.add('KEYS', '$label: button + Enter worked; later $label presses use the button (this session)');
          notifyListeners();
          return;
        }
      }
    }
    _reportIgnored(label, bytes, r, n);
  }

  /// The "[Fn ...]" button for F[n] on screen: the tapped one when [row]/[col]
  /// are given, otherwise the first bracketed one (or any label).
  ({int row, int s, int e, String text})? _findFKeyButton(int n, {int? row, int? col}) {
    ({int row, int s, int e, String text}) make(int r, (int, int, int) z) {
      final t = emu.rowText(r);
      return (row: r, s: z.$2, e: z.$3, text: t.substring(z.$2, z.$3 + 1).trim());
    }

    if (row != null && col != null) {
      for (final z in _fKeyZones(emu.rowText(row))) {
        if (z.$1 == n && col >= z.$2 - 1 && col <= z.$3 + 1) return make(row, z);
      }
    }
    ({int row, int s, int e, String text})? any;
    for (var r = 0; r < emu.rows; r++) {
      final t = emu.rowText(r);
      for (final z in _fKeyZones(t)) {
        if (z.$1 != n) continue;
        if (t[z.$2] == '[') return make(r, z);
        any ??= make(r, z);
      }
    }
    return any;
  }

  /// Moves the cursor onto the button at [row] cols [s]..[e] (SAP RF hosts put
  /// the cursor inside a focused button), checking where the host really put it
  /// after every key: Up/Down towards the row first, then Tab round the screen.
  /// Stops when the cursor comes back to a place it has already been.
  Future<bool> _gotoButton(int row, int s, int e) async {
    bool inZone() => emu.cy == row && emu.cx >= s - 1 && emu.cx <= e + 1;
    for (final useTab in [false, true]) {
      final seen = <int>{};
      for (var step = 0; step < 20 && !inZone(); step++) {
        if (!seen.add(emu.cy * 1000 + emu.cx)) break;
        final List<int> key;
        final String name;
        if (useTab) {
          key = const [9];
          name = 'Tab';
        } else {
          if (emu.cy == row) break; // right row, wrong item: arrows cannot pick it
          final down = row > emu.cy;
          key = KeyMap.bytes(down ? TermKey.down : TermKey.up, config.termType,
              appCursor: emu.appCursor, overrides: overrides);
          name = down ? 'Down' : 'Up';
        }
        final x0 = emu.cx, y0 = emu.cy;
        sendBytes(key, label: 'Button → $name');
        await _settle();
        final moved = await _movedAfterWait(x0, y0);
        AppLog.instance.add('NAV', 'to button: $name cursor $x0,$y0 -> ${emu.cx},${emu.cy} (button row $row cols $s-$e)');
        if (!moved) break;
      }
      if (inZone()) return true;
    }
    return inZone();
  }

  /// Goes to F[n]'s button [b] and presses Enter - only if the screen is still
  /// the one the F-key was pressed on ([before]), so a late answer from the host
  /// can never make this press Enter on a different screen.
  Future<bool> _pressFKeyButton(int n, ({int row, int s, int e, String text}) b, List<String> before) async {
    _navBusy = true;
    try {
      if (!await _gotoButton(b.row, b.s, b.e)) {
        AppLog.instance.add('NAV', 'F$n: could not put the cursor on "${b.text}" (cursor ${emu.cx},${emu.cy})');
        return false;
      }
      final now = _rows();
      var differ = 0;
      for (var r = 0; r < emu.rows; r++) {
        if (now[r] != before[r]) differ++;
      }
      if (now[b.row].substring(b.s, b.e + 1).trim() != b.text || differ > 2) {
        AppLog.instance.add('NAV', 'F$n: screen changed while moving to the button - Enter NOT sent');
        return false;
      }
      final enter = KeyMap.bytes(TermKey.enter, config.termType, overrides: overrides);
      sendBytes(enter, label: 'F$n button → Enter');
      return await _watchReaction('F$n button+Enter', enter) == FKeyReaction.changed;
    } finally {
      _navBusy = false;
    }
  }

  /// Sends one candidate code for F[n] and reports whether the host reacted.
  /// Used by "Find F-key codes"; the key's saved code is not changed.
  Future<FKeyReaction> probeFKey(int n, List<int> bytes, String name) async {
    if (state != SessionState.connected) return FKeyReaction.none;
    sendBytes(bytes, label: 'PROBE F$n $name');
    final r = await _watchReaction('F$n probe $name', bytes);
    final t = DateTime.now();
    String two(int v) => v.toString().padLeft(2, '0');
    probeResults.add('${two(t.hour)}:${two(t.minute)}:${two(t.second)}  F$n  ${hexBytes(bytes).padRight(15)}  '
        '${r == FKeyReaction.changed ? 'HOST REACTED' : r == FKeyReaction.typed ? 'typed as text' : 'no reaction'}  ($name)');
    return r;
  }

  /// Saves [bytes] as the code for F[n] (a per-key override, kept for this
  /// terminal type) so that F[n] keeps working on the host.
  Future<void> setFKeyCode(int n, List<int> bytes) async {
    final k = TermKey.values[n - 1];
    final o = Map<String, String>.from(overrides)..[k.name] = KeyMap.formatEscapes(bytes);
    overrides = o;
    _fkeyCodeWorks.remove(n);
    _fkeyViaButton.remove(n);
    AppLog.instance.add('KEYS', 'F$n code saved: ${hexBytes(bytes)}');
    notifyListeners();
    await KeyOverrideStore.save(config.termType, o);
  }

  void sendText(String text) {
    if (text.isEmpty) return;
    if (ctrlArmed) {
      ctrlArmed = false;
      final c = text.codeUnitAt(0);
      if (c >= 0x40 && c <= 0x7F) {
        sendBytes([c & 0x1F], label: 'Ctrl+${text[0].toUpperCase()}');
        return;
      }
      notifyListeners();
    }
    final bytes = config.utf8 ? utf8.encode(text) : latin1.encode(_latin1Safe(text));
    sendBytes(bytes, secret: true);
  }

  String _latin1Safe(String s) =>
      String.fromCharCodes(s.runes.map((r) => r < 256 ? r : 0x3F));

  void toggleCtrl() {
    ctrlArmed = !ctrlArmed;
    notifyListeners();
  }

  void cycleTouchMode() {
    touchMode = TouchMode.values[(touchMode.index + 1) % TouchMode.values.length];
    notifyListeners();
  }

  void toggleRawEscapes() {
    emu.rawMode = !emu.rawMode;
    notifyListeners();
  }

  void toggleShowBytes() {
    showBytes = !showBytes;
    notifyListeners();
  }

  // --------------------------------------------------------------- touch

  static final RegExp _fKey = RegExp(r'(?<![A-Za-z0-9])F(1[0-2]|[1-9])(?![0-9])');
  // A numbered menu item such as "[2.Process Orders >]" or "2) Orders",
  // within the first few columns of the row.
  static final RegExp _menuLine = RegExp(r'^\s{0,4}[\[\(]?\s*(\d{1,2})\s*[\.\)\]:]\s*\S');
  static final RegExp _selectRow = RegExp(r'\b(slct|select|selection|choice|option)\b', caseSensitive: false);

  bool _navBusy = false;

  static final RegExp _nextF = RegExp(r'^F(1[0-2]|[1-9])(?![0-9])');

  /// The F-key whose whole label ("[F2 Clear]", "F3 Back") covers [col], or null.
  /// The label is the F-number plus the words after it, up to "]", the next
  /// label, or a double space - so tapping "Clear" works as well as "F2".
  int? fKeyAt(String text, int col) {
    final zones = _fKeyZones(text);
    for (final z in zones) {
      if (col >= z.$2 && col <= z.$3) return z.$1;
    }
    for (final z in zones) {
      if (col >= z.$2 - 1 && col <= z.$3 + 1) return z.$1;
    }
    return null;
  }

  /// Every F-key label on a row: (F-number, start col, end col inclusive).
  List<(int, int, int)> _fKeyZones(String text) {
    final zones = <(int, int, int)>[];
    for (final m in _fKey.allMatches(text)) {
      var s = m.start;
      if (s > 1 && text[s - 1] == ' ' && text[s - 2] == '[') {
        s -= 2;
      } else if (s > 0 && text[s - 1] == '[') {
        s -= 1;
      }
      var e = m.end;
      while (e < text.length) {
        final ch = text[e];
        if (ch == ']') {
          e++;
          break;
        }
        if (ch == '[') break;
        if (ch == ' ') {
          if (e + 1 < text.length && text[e + 1] == ' ') break;
          if (_nextF.hasMatch(text.substring(e + 1))) break;
        }
        e++;
      }
      zones.add((int.parse(m.group(1)!), s, e - 1));
    }
    return zones;
  }

  /// Handles a tap on terminal cell ([col],[row]).
  /// Smart mode, in order: tapped "F3" style label -> that F-key;
  /// numbered menu line -> go to the select field, type its number + Enter;
  /// otherwise move the cursor there.
  void handleTap(int col, int row, {double rowFrac = 0.5}) {
    if (state != SessionState.connected || touchMode == TouchMode.off) return;
    if (_navBusy) return;
    col = col.clamp(0, emu.cols - 1).toInt();
    final tapped = row;
    row = _snapRow(row, rowFrac);
    AppLog.instance.add('TAP', 'col $col row $tapped'
        '${row != tapped ? ' snapped to row $row' : ''}  (cursor now ${emu.cx},${emu.cy})');

    if (touchMode == TouchMode.smart) {
      final text = emu.rowText(row);

      final fk = fKeyAt(text, col);
      if (fk != null) {
        AppLog.instance.add('TAP', 'F$fk label');
        pressFKey(fk, row: row, col: col);
        return;
      }

      final menu = _menuLine.firstMatch(text);
      if (menu != null && !text.contains('_') && !text.contains(':')) {
        AppLog.instance.add('TAP', 'menu item ${menu.group(1)}');
        _menuSelect(menu.group(1)!);
        return;
      }
    }

    _navigateTo(col, row);
  }

  /// True when row [r] holds something worth tapping: a numbered menu line,
  /// an F-key label, or a field / highlighted button.
  bool _isTarget(int r) {
    if (r < 0 || r >= emu.rows) return false;
    final t = emu.rowText(r);
    return _menuLine.hasMatch(t) || _fKey.hasMatch(t) || emu.rowHasFields(r);
  }

  /// A finger is much bigger than one terminal row, and SAP screens leave blank
  /// rows between items and put a label on the row above each field. So a tap
  /// that misses is moved to the item it was meant for:
  ///  - a label row directly above a field -> that field;
  ///  - a blank row next to an item -> the nearer item (up to 2 rows away).
  int _snapRow(int row, double frac) {
    row = row.clamp(0, emu.rows - 1).toInt();
    if (_isTarget(row)) return row;
    final text = emu.rowText(row).trim();
    if (text.isNotEmpty) {
      // "Plant" label, field on the next row
      if (row + 1 < emu.rows && emu.rowHasFields(row + 1)) return row + 1;
      return row;
    }
    final up = _isTarget(row - 1), down = _isTarget(row + 1);
    if (up && down) return frac < 0.5 ? row - 1 : row + 1;
    if (up) return row - 1;
    if (down) return row + 1;
    final up2 = _isTarget(row - 2), down2 = _isTarget(row + 2);
    if (up2 && down2) return frac < 0.5 ? row - 2 : row + 2;
    if (up2) return row - 2;
    if (down2) return row + 2;
    return row;
  }

  int? _findSelectRow() {
    for (var r = 0; r < emu.rows; r++) {
      final t = emu.rowText(r);
      if (_selectRow.hasMatch(t) && _menuLine.firstMatch(t) == null) return r;
    }
    return null;
  }

  Future<void> _menuSelect(String digits) async {
    _navBusy = true;
    try {
      final sel = _findSelectRow();
      if (sel != null && emu.cy != sel) {
        final m = _selectRow.firstMatch(emu.rowText(sel));
        final ok = emu.fields().isNotEmpty
            ? await _gotoField(sel, (m?.end ?? 0) + 1)
            : (await _stepToRow(sel));
        if (!ok && emu.cy != sel) {
          lastSent = 'Menu $digits  →  could not reach the select field';
          notifyListeners();
          return;
        }
      }
      sendBytes(digits.codeUnits, label: 'Menu $digits');
      sendKey(TermKey.enter);
    } finally {
      _navBusy = false;
    }
  }

  /// How long to wait for the host's first answer to a key, and how long the
  /// screen must then stay quiet. The client's live host (over VPN) answers in
  /// well over 450 ms at times; reading the cursor too early made the app send
  /// extra keys and land in the wrong field / column.
  Duration settleFirst = const Duration(milliseconds: 1200);
  Duration settleQuiet = const Duration(milliseconds: 220);
  Duration settlePatient = const Duration(milliseconds: 2500);
  static const Duration _settleHardCap = Duration(milliseconds: 4000);

  /// Milliseconds the host took to start answering the last key (0 = no answer).
  int lastLatencyMs = 0;

  /// Waits for the host to answer a key: up to [wait] (default [settleFirst]) for
  /// the first change on screen, then until the screen has been quiet for
  /// [settleQuiet] (never longer than 4 s in total).
  Future<void> _settle({Duration? wait}) {
    final done = Completer<void>();
    final sw = Stopwatch()..start();
    Timer? quiet;
    Timer? first;
    Timer? cap;
    var answered = false;
    lastLatencyMs = 0;
    late VoidCallback listener;
    void finish() {
      if (done.isCompleted) return;
      quiet?.cancel();
      first?.cancel();
      cap?.cancel();
      emu.removeListener(listener);
      done.complete();
    }

    listener = () {
      if (!answered) {
        answered = true;
        lastLatencyMs = sw.elapsedMilliseconds;
        first?.cancel();
        cap = Timer(_settleHardCap, finish);
      }
      quiet?.cancel();
      quiet = Timer(settleQuiet, finish);
    };
    first = Timer(wait ?? settleFirst, finish);
    emu.addListener(listener);
    return done.future;
  }

  /// The cursor did not move after a key. Before believing that, give a slow host
  /// extra time to answer; returns true if the cursor moved in the meantime.
  Future<bool> _movedAfterWait(int cx0, int cy0) async {
    if (emu.cx != cx0 || emu.cy != cy0) return true;
    await _settle(wait: settlePatient);
    final moved = emu.cx != cx0 || emu.cy != cy0;
    AppLog.instance.add('NAV', 'waited for a late reply: ${moved ? 'cursor moved to ${emu.cx},${emu.cy}' : 'host really ignored the key'}');
    return moved;
  }

  /// Moves the cursor vertically to [target] one key at a time, checking where
  /// the host actually put it after each key. This is what makes it work on
  /// forms where an arrow key jumps to the next field instead of one cell.
  Future<bool> _stepToRow(int target) async {
    var useTab = false;
    var triedTab = false;
    var steps = 0;
    while (steps < 12) {
      final cx0 = emu.cx, cy0 = emu.cy;
      if (cy0 == target) return true;
      final down = target > cy0;
      if (useTab) {
        sendBytes(down ? const [9] : const [0x1B, 0x5B, 0x5A], label: 'Touch → ${down ? 'Tab' : 'Shift+Tab'}');
      } else {
        sendKey(down ? TermKey.down : TermKey.up);
      }
      steps++;
      await _settle();
      final moved = await _movedAfterWait(cx0, cy0);
      final cx1 = emu.cx, cy1 = emu.cy;
      AppLog.instance.add('NAV', 'step ${useTab ? 'tab' : down ? 'down' : 'up'}: cursor $cx0,$cy0 -> $cx1,$cy1 (target row $target, host ${lastLatencyMs}ms)');
      if (!moved) {
        // Host ignored the key: try Tab once, otherwise give up.
        if (!triedTab && !useTab) {
          triedTab = true;
          useTab = true;
          continue;
        }
        return false;
      }
      final before = (cy0 - target).abs();
      final after = (cy1 - target).abs();
      if (cy1 != cy0 && after >= before && cy1 != target) {
        // Went the wrong way or past the target: step back once and stop.
        if (useTab) {
          sendBytes(down ? const [0x1B, 0x5B, 0x5A] : const [9], label: 'Touch → back');
        } else {
          sendKey(down ? TermKey.up : TermKey.down);
        }
        await _settle();
        return emu.cy == target;
      }
    }
    return emu.cy == target;
  }

  static const List<int> _shiftTab = [0x1B, 0x5B, 0x5A];

  /// Index of the field the cursor is in (or the last one before it), -1 if none.
  int _fieldIndexAt(List<(int, int, int)> f, int cx, int cy) {
    var idx = -1;
    for (var i = 0; i < f.length; i++) {
      final (r, s, e) = f[i];
      if (r == cy && cx >= s && cx <= e) return i;
      if (r < cy || (r == cy && s <= cx)) idx = i;
    }
    return idx;
  }

  /// Moves to the field on [row] nearest [col] with Tab / Shift+Tab, checking
  /// where the cursor really is after every key. SAP RF hosts ignore the arrow
  /// keys on many screens but always honour Tab, and Tab visits the fields in
  /// reading order, so this is the reliable way to get to a field.
  Future<bool> _gotoField(int row, int col) async {
    var fields = emu.fields();
    (int, int, int)? target;
    var best = 1 << 30;
    for (final f in fields) {
      if (f.$1 != row) continue;
      final d = col < f.$2 ? f.$2 - col : (col > f.$3 ? col - f.$3 : 0);
      if (d < best) {
        best = d;
        target = f;
      }
    }
    if (target == null) {
      AppLog.instance.add('NAV', 'no field on row $row');
      return false;
    }
    bool inTarget() => emu.cy == target!.$1 && emu.cx >= target.$2 && emu.cx <= target.$3;
    final seen = <int>{};
    var failedKeys = 0;
    for (var step = 0; step < fields.length + 4 && !inTarget(); step++) {
      fields = emu.fields();
      final t = fields.indexWhere((f) => f.$1 == target!.$1 && f.$2 == target.$2);
      if (t < 0) break;
      final cur = _fieldIndexAt(fields, emu.cx, emu.cy);
      // Always go in reading order, never "the short way round": the host can
      // have focus stops we cannot see (unhighlighted buttons), so wrapping
      // around would count wrong.
      var useTab = cur < t;
      if (failedKeys == 1) useTab = !useTab; // first direction did nothing: try the other
      final cx0 = emu.cx, cy0 = emu.cy;
      sendBytes(useTab ? const [9] : _shiftTab, label: 'Touch → ${useTab ? 'Tab' : 'Shift+Tab'}');
      await _settle();
      final latency = lastLatencyMs;
      final moved = await _movedAfterWait(cx0, cy0);
      AppLog.instance.add('NAV', '${useTab ? 'tab' : 'shift-tab'}: cursor $cx0,$cy0 -> ${emu.cx},${emu.cy} (target row ${target.$1} field $t, host ${latency}ms)');
      if (!moved) {
        failedKeys++;
        if (failedKeys >= 2) break;
        continue;
      }
      failedKeys = 0;
      if (!seen.add(emu.cy * 1000 + emu.cx) && !inTarget()) {
        // visiting the same place twice: the host's order differs from ours
        if (!seen.add(-(emu.cy * 1000 + emu.cx))) break;
      }
    }
    return inTarget();
  }

  /// Puts the cursor on the tapped column inside a field that already has text,
  /// so a value can be edited in the middle. Empty fields keep the cursor at the
  /// start. Checks where the cursor really is and corrects up to twice; if a key
  /// ever pushes the cursor out of the field, goes back to the field start.
  Future<int> _placeInField(int row, int col) async {
    final span = emu.fieldSpan(row, col);
    if (span == null) return 0;
    final content = emu.rowText(row).substring(span.$1, span.$2 + 1).trim();
    if (content.isEmpty) return 0;
    // Do not go past the end of the typed text.
    final lastChar = span.$1 + emu.rowText(row).substring(span.$1, span.$2 + 1).trimRight().length;
    final target = col.clamp(span.$1, lastChar.clamp(span.$1, span.$2)).toInt();
    var total = 0;
    for (var pass = 0; pass < 3; pass++) {
      final dx = target - emu.cx;
      if (emu.cy != row || dx == 0) break;
      final k = dx < 0 ? TermKey.left : TermKey.right;
      final b = KeyMap.bytes(k, config.termType, appCursor: emu.appCursor, overrides: overrides);
      final seq = <int>[];
      for (var i = 0; i < dx.abs().clamp(0, 60); i++) {
        seq.addAll(b);
      }
      final x0 = emu.cx;
      sendBytes(seq, label: 'Touch → ${dx.abs()}x ${dx < 0 ? 'left' : 'right'}');
      total += dx.abs();
      await _settle();
      final latency = lastLatencyMs;
      final moved = emu.cy != row || await _movedAfterWait(x0, row);
      AppLog.instance.add('NAV', 'in-field move: cursor $x0 -> ${emu.cx},${emu.cy} (wanted col $target, host ${latency}ms)');
      if (!moved) break; // host ignores left/right here
    }
    if (emu.cy != row || emu.cx < span.$1 || emu.cx > span.$2) {
      AppLog.instance.add('NAV', 'cursor left the field - returning');
      await _gotoField(row, span.$1);
    }
    return total;
  }

  /// Moves the cursor left/right inside row [row] to column [x], checking where it
  /// really is after each batch of keys (the host may be slow). True on success.
  Future<bool> _cursorXTo(int row, int x) async {
    for (var pass = 0; pass < 3; pass++) {
      final dx = x - emu.cx;
      if (emu.cy != row) return false;
      if (dx == 0) return true;
      final b = KeyMap.bytes(dx < 0 ? TermKey.left : TermKey.right, config.termType,
          appCursor: emu.appCursor, overrides: overrides);
      final seq = <int>[];
      for (var i = 0; i < dx.abs().clamp(0, 80); i++) {
        seq.addAll(b);
      }
      final x0 = emu.cx;
      sendBytes(seq, label: 'Clear field → ${dx.abs()}x ${dx < 0 ? 'left' : 'right'}');
      await _settle();
      if (emu.cy == row && !await _movedAfterWait(x0, row)) return false;
    }
    return emu.cy == row && emu.cx == x;
  }

  /// Clears the input field under the cursor by itself (does not depend on what
  /// the host's F2 "Clr" does): goes to the start of the field, overwrites it
  /// with spaces, and puts the cursor back at the start. If the host jumps to
  /// the next field when the last character is typed, comes back with Shift+Tab.
  /// Returns true when the field is empty afterwards.
  Future<bool> clearField() async {
    if (state != SessionState.connected || _navBusy) return false;
    _navBusy = true;
    try {
      final row = emu.cy;
      final span = emu.fieldSpan(row, emu.cx);
      if (span == null || emu.cx < span.$1 || emu.cx > span.$2) {
        lastSent = 'Clear field: put the cursor in a field first';
        AppLog.instance.add('NAV', 'clear field: cursor ${emu.cx},${emu.cy} is not in a field');
        notifyListeners();
        return false;
      }
      final (start, end) = span;
      final width = end - start + 1;
      bool blank() => emu.rowText(row).substring(start, end + 1).trim().isEmpty;
      AppLog.instance.add('NAV', 'clear field: row $row cols $start-$end, cursor ${emu.cx}');
      if (!await _cursorXTo(row, start)) {
        AppLog.instance.add('NAV', 'clear field: could not reach the field start');
      }
      if (emu.cy == row && emu.cx == start && !blank()) {
        sendBytes(List<int>.filled(width, 0x20), label: 'Clear field ($width spaces)');
        await _settle();
        await _movedAfterWait(start, row); // slow host: give it time to finish echoing
        // Auto-skip: typing the last character may have jumped to the next field.
        for (var i = 0; i < 2 && (emu.cy != row || emu.cx < start || emu.cx > end); i++) {
          final x0 = emu.cx, y0 = emu.cy;
          sendBytes(_shiftTab, label: 'Clear field → back');
          await _settle();
          await _movedAfterWait(x0, y0);
        }
        if (emu.cy == row && emu.cx != start) await _cursorXTo(row, start);
        if (!blank()) {
          // Host refused spaces (e.g. numeric field): try Delete from the start.
          final del = KeyMap.bytes(TermKey.delete, config.termType, overrides: overrides);
          final seq = <int>[];
          for (var i = 0; i < width; i++) {
            seq.addAll(del);
          }
          if (emu.cy == row && emu.cx == start) {
            sendBytes(seq, label: 'Clear field (Delete x$width)');
            await _settle();
          }
        }
      }
      final ok = blank();
      lastSent = ok ? 'Field cleared' : 'Clear field: host did not accept it (menu > Send log)';
      AppLog.instance.add('NAV', 'clear field: ${ok ? 'done' : 'FAILED'}, cursor ${emu.cx},${emu.cy}');
      notifyListeners();
      return ok;
    } finally {
      _navBusy = false;
    }
  }

  Future<void> _navigateTo(int col, int row) async {
    _navBusy = true;
    var sent = 0;
    try {
      if (emu.fields().isNotEmpty) {
        // Form screen: Tab between fields, never guess with arrow keys.
        if (!emu.rowHasFields(row)) {
          lastSent = 'Touch ($col,$row)  →  no field here';
          AppLog.instance.add('NAV', 'no field at col $col row $row - ignored');
          notifyListeners();
          return;
        }
        final ok = await _gotoField(row, col);
        if (ok) {
          sent = await _placeInField(row, col);
        }
        lastSent = 'Touch ($col,$row)  →  cursor ${emu.cx},${emu.cy}${sent > 0 ? '  ($sent moves)' : ''}';
        AppLog.instance.add('NAV', 'done: wanted col $col row $row, cursor is ${emu.cx},${emu.cy}${ok ? '' : '  (MISSED)'}');
        notifyListeners();
        return;
      }
      if (row != emu.cy) {
        await _stepToRow(row);
      }
      if (emu.cy == row) {
        // Stay inside the field under the finger when there is one.
        final span = emu.fieldSpan(row, col);
        var target = col;
        var ok = true;
        if (span != null) {
          target = col.clamp(span.$1, span.$2).toInt();
          ok = emu.cx >= span.$1 && emu.cx <= span.$2;
        } else if (emu.rowHasFields(row)) {
          ok = false; // tapped between fields: stay on the field we reached
        }
        final dx = target - emu.cx;
        if (ok && dx != 0) {
          final k = dx < 0 ? TermKey.left : TermKey.right;
          final b = KeyMap.bytes(k, config.termType, appCursor: emu.appCursor, overrides: overrides);
          final seq = <int>[];
          for (var i = 0; i < dx.abs().clamp(0, 80); i++) {
            seq.addAll(b);
          }
          sendBytes(seq);
          sent = dx.abs();
          await _settle();
        }
      }
      lastSent = 'Touch ($col,$row)  →  cursor ${emu.cx},${emu.cy}${sent > 0 ? '  ($sent moves)' : ''}';
      AppLog.instance.add('NAV', 'done: wanted col $col row $row, cursor is ${emu.cx},${emu.cy}${emu.cy == row ? '' : '  (MISSED)'}');
      notifyListeners();
    } finally {
      _navBusy = false;
    }
  }

  // ----------------------------------------------------------- text size

  TextSize textSize = TextSize.large;
  double panX = 0;

  Future<void> _loadTextSize() async {
    try {
      final p = await SharedPreferences.getInstance();
      final i = p.getInt('text_size');
      if (i != null && i >= 0 && i < TextSize.values.length) textSize = TextSize.values[i];
    } catch (_) {}
  }

  Future<void> cycleTextSize() async {
    textSize = TextSize.values[(textSize.index + 1) % TextSize.values.length];
    panX = 0;
    notifyListeners();
    try {
      final p = await SharedPreferences.getInstance();
      await p.setInt('text_size', textSize.index);
    } catch (_) {}
  }

  void panHorizontally(double dx, double minX) {
    final v = (panX + dx).clamp(minX < 0 ? minX : 0, 0).toDouble();
    if (v != panX) {
      panX = v;
      notifyListeners();
    }
  }

  // ------------------------------------------------------------- support log

  String _summary() =>
      '${protocolLabel(config.protocol)} ${config.host}:${config.port}  terminal ${termLabel(config.termType)}'
      '  ${config.cols}x${config.rows}  touch ${touchLabel(touchMode)}  text ${textSizeLabel(textSize)}';

  /// Text at the top of an exported log (no passwords).
  /// Every "Find F-key codes" try this session, one line each, for the log header.
  final List<String> probeResults = [];

  /// The bytes each F-key sends right now (code set + per-key overrides), and
  /// which keys this session pressed through their on-screen button instead.
  String fKeyCodesReport() {
    final b = StringBuffer('F-key code set: ${fkeyStyle.name} (${fkeyStyleLabel(fkeyStyle)})\n');
    for (var n = 1; n <= 12; n++) {
      final k = TermKey.values[n - 1];
      final bytes = KeyMap.bytes(k, config.termType, overrides: overrides, style: fkeyStyle);
      final tags = [
        if (overrides.containsKey(k.name)) 'own code',
        if (_fkeyCodeWorks.contains(n)) 'code worked',
        if (_fkeyViaButton.contains(n)) 'code IGNORED - used button+Enter',
      ];
      b.writeln('  F$n  ${hexBytes(bytes).padRight(15)}${tags.isEmpty ? '' : '  ${tags.join(', ')}'}');
    }
    b.writeln('F-key probe results (Find F-key codes):');
    if (probeResults.isEmpty) b.writeln('  (none run)');
    for (final p in probeResults) {
      b.writeln('  $p');
    }
    return b.toString();
  }

  String logHeader() => 'app $kBuildTag\nandroid ${Platform.operatingSystemVersion}\n${_summary()}\n'
      'state $state  cursor ${emu.cx},${emu.cy}  utf8 ${config.utf8}  backspace ${config.backspaceDel ? '7F' : '08'}\n'
      '${fKeyCodesReport()}';

  String exportLog() => AppLog.instance.export(header: logHeader(), screen: emu.dumpScreen());
}
