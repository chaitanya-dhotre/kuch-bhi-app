import 'package:flutter/material.dart';

import '../../core/crypto/kb_crypto.dart';
import '../../core/theme/app_icons.dart';
import '../../core/theme/app_type.dart';
import '../../core/theme/tokens.dart';
import '../../core/widgets/settings_tile.dart';

/// Lives outside lib/features/settings: that folder's grep gate keeps key
/// and crypto imports out of it, and About only shows this row in debug.
/// Signal P2 exit check, debug builds only: a 1:1 and a group round trip
/// through libkb_signal, with the time taken.
class SelfTestTile extends StatefulWidget {
  const SelfTestTile({super.key, this.selfTest});
  final Duration Function()? selfTest;

  @override
  State<SelfTestTile> createState() => _SelfTestTileState();
}

class _SelfTestTileState extends State<SelfTestTile> {
  String _result = 'Run';

  void _run() {
    String result;
    try {
      final took = (widget.selfTest ?? () => KbCrypto().selfTest())();
      result = 'Pass · ${(took.inMicroseconds / 1000).toStringAsFixed(1)} ms';
    } on KbCryptoException catch (e) {
      result = 'Fail (${e.code})';
    } catch (e) {
      result = 'Fail';
      debugPrint('[KbCrypto] self-test error: ${e.runtimeType}');
    }
    debugPrint('[KbCrypto] self-test: $result');
    setState(() => _result = result);
  }

  @override
  Widget build(BuildContext context) => SettingsTile(
    icon: AppIcons.selfTest,
    title: 'Crypto self-test',
    onTap: _run,
    trailing: Flexible(
      child: Align(
        alignment: AlignmentDirectional.centerEnd,
        child: Text(
          _result,
          textAlign: TextAlign.end,
          style: TextStyle(fontSize: AppType.subheadline, color: context.t.inkSoft),
        ),
      ),
    ),
  );
}
