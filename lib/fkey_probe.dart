import 'package:flutter/material.dart';

import 'keymap.dart';
import 'session.dart';

/// "Find F-key codes": tries every known code for one F-key on the live host and
/// shows which one the host reacts to, so it can be saved for that key.
///
/// Each "Send" really presses the key on the host, so use it on a screen where
/// that key is harmless (for example F5 Detail), not on a confirm / save key.
class FKeyProbeSheet extends StatefulWidget {
  const FKeyProbeSheet({super.key, required this.session, this.initialKey = 7});
  final TerminalSession session;
  final int initialKey;

  @override
  State<FKeyProbeSheet> createState() => _FKeyProbeSheetState();
}

class _FKeyProbeSheetState extends State<FKeyProbeSheet> {
  late int n = widget.initialKey;
  final Map<String, FKeyReaction?> results = {};
  String? busy;
  String? saved;

  Future<void> _send(String name, List<int> bytes) async {
    setState(() => busy = name);
    final r = await widget.session.probeFKey(n, bytes, name);
    if (!mounted) return;
    setState(() {
      busy = null;
      results['$n|$name'] = r;
    });
  }

  String _text(FKeyReaction? r) => switch (r) {
        null => '',
        FKeyReaction.changed => 'Host reacted',
        FKeyReaction.none => 'No reaction',
        FKeyReaction.typed => 'Host typed it as text - wrong code',
      };

  @override
  Widget build(BuildContext context) {
    final cands = KeyMap.candidates(n);
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('Find F-key codes', style: TextStyle(fontSize: 17, fontWeight: FontWeight.bold)),
            const SizedBox(height: 4),
            const Text(
              'Each Send really presses the key on the host. Use a screen where that key is harmless (e.g. F5 Detail), not Save / Confirm.',
              style: TextStyle(fontSize: 12, color: Colors.black54),
            ),
            const SizedBox(height: 4),
            const Text(
              'Tip: on a screen with [F5 Detail], probe F5. If a code there works, use its set for all F-keys - '
              'F6-F12 (including F7) normally follow the same set.',
              style: TextStyle(fontSize: 12, color: Colors.black54),
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 6,
              children: [
                for (var i = 1; i <= 12; i++)
                  ChoiceChip(
                    label: Text('F$i'),
                    selected: n == i,
                    visualDensity: VisualDensity.compact,
                    onSelected: busy != null ? null : (_) => setState(() => n = i),
                  ),
              ],
            ),
            const SizedBox(height: 8),
            Flexible(
              child: ListView(
                shrinkWrap: true,
                children: [
                  for (final c in cands)
                    Builder(builder: (context) {
                      final r = results['$n|${c.name}'];
                      return ListTile(
                        dense: true,
                        contentPadding: EdgeInsets.zero,
                        title: Text(c.name, style: const TextStyle(fontSize: 13)),
                        subtitle: r == null
                            ? null
                            : Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    _text(r),
                                    style: TextStyle(
                                      fontSize: 12,
                                      fontWeight: FontWeight.w600,
                                      color: r == FKeyReaction.changed ? Colors.green.shade700 : Colors.red.shade700,
                                    ),
                                  ),
                                  if (r == FKeyReaction.changed)
                                    Wrap(
                                      spacing: 4,
                                      children: [
                                        TextButton(
                                          onPressed: () async {
                                            await widget.session.setFKeyCode(n, c.bytes);
                                            if (mounted) setState(() => saved = 'F$n will now send ${hexBytes(c.bytes)}');
                                          },
                                          child: Text('Use for F$n only'),
                                        ),
                                        // The code belongs to whole sets: F5-F12 usually all
                                        // follow the same set, so one probe can fix them all.
                                        for (final st in c.styles)
                                          TextButton(
                                            onPressed: () async {
                                              await widget.session.setFKeyStyle(st);
                                              if (mounted) setState(() => saved = 'All F-keys now use: ${fkeyStyleLabel(st)}');
                                            },
                                            child: Text('Use this set for all F-keys (${st.name})'),
                                          ),
                                      ],
                                    ),
                                ],
                              ),
                        trailing: busy == c.name
                            ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))
                            : OutlinedButton(
                                onPressed: busy != null ? null : () => _send(c.name, c.bytes),
                                child: const Text('Send'),
                              ),
                      );
                    }),
                ],
              ),
            ),
            if (saved != null)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Text(saved!, style: TextStyle(color: Colors.green.shade800, fontWeight: FontWeight.w600)),
              ),
          ],
        ),
      ),
    );
  }
}
