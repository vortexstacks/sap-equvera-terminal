import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sap_terminal/connect_screen.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  SharedPreferences.setMockInitialValues({});

  testWidgets('host and port take their own text; port is digits only', (t) async {
    await t.pumpWidget(const MaterialApp(home: ConnectScreen()));
    await t.pumpAndSettle();
    final host = find.widgetWithText(TextFormField, 'Host / IP');
    final port = find.widgetWithText(TextFormField, 'Port');
    await t.tap(host);
    await t.pump();
    await t.enterText(host, '172.23.227.158');
    await t.tap(port);
    await t.pump();
    await t.enterText(port, '2a3b');
    await t.pump();
    expect(t.widget<TextFormField>(host).controller!.text, '172.23.227.158');
    expect(t.widget<TextFormField>(port).controller!.text, '23');
  });
}
