# Local SAP-style Telnet test server

A small Python server (no packages to install) that behaves like a SAP RF host, for testing the
Android app without the client's server.

```
python sap_telnet_server.py 2323
```

Connect the app with Protocol = Telnet, Port = 2323 and Host =
- `127.0.0.1` if the phone is on USB and you ran `adb reverse tcp:2323 tcp:2323`, or
- this PC's Wi-Fi IP (phone on the same Wi-Fi; allow Python through the Windows firewall).

It serves a menu (Slct field, numbered items, F3/F4/F8 buttons) and three forms. Up/Down/Tab **jump**
from field to field (they do not move cell by cell), and F-keys are decoded for the terminal type
the app announces (VT100 / VT220 / ANSI). Every key received is written to `sap_server.log` with its
raw bytes, so you can see what each tap and key press sent.

Automated end-to-end check (server running): from the app folder run
`SAP_LOCAL_PORT=2323 flutter test test/local_server_test.dart`.

This is written from what was seen in the client's video. It is not their Georgia SoftWorks host.
