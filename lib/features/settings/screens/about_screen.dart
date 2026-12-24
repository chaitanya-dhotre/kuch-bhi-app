import 'package:flutter/foundation.dart' show kDebugMode;
import 'package:flutter/material.dart';
import 'package:package_info_plus/package_info_plus.dart';

import '../../../core/constants/app_constants.dart';
import '../../../core/theme/app_icons.dart';
import '../../../core/theme/app_type.dart';
import '../../../core/theme/page_motion.dart';
import '../../../core/theme/tokens.dart';
import '../../../core/widgets/floating.dart';
import '../../../core/widgets/settings_tile.dart';
import '../../../core/widgets/skeleton.dart';
import '../../debug/self_test_tile.dart';
import '../../mascot/capy.dart';
import 'licences_screen.dart';

class AboutScreen extends StatefulWidget {
  const AboutScreen({super.key, this.selfTest});

  /// The debug crypto self-test; null runs the real library on tap.
  final Duration Function()? selfTest;

  @override
  State<AboutScreen> createState() => _AboutScreenState();
}

class _AboutScreenState extends State<AboutScreen> {
  // E2: created once, not on every build.
  late final Future<PackageInfo> _info = PackageInfo.fromPlatform();

  @override
  Widget build(BuildContext context) {
    final t = context.t;
    return Scaffold(
      backgroundColor: t.bg,
      body: FloatingPage(
        title: 'About',
        child: FutureBuilder<PackageInfo>(
          future: _info,
          builder: (context, snapshot) {
            final info = snapshot.data;
            final version = info == null
                ? null
                : '${info.version} (${info.buildNumber})';
            final valueStyle = TextStyle(fontSize: AppType.subheadline, color: t.inkSoft);
            final Widget versionValue = snapshot.hasError
                ? Text('Unknown', style: valueStyle)
                : version == null
                ? const SkeletonGroup(child: Skeleton(width: 64, height: 14))
                : Text(version, style: valueStyle, textAlign: TextAlign.end);
  
            return ListView(
              padding: const EdgeInsets.fromLTRB(12, 20, 12, 24),
              children: [
                const TopRoom(),
                const Center(child: Capy(CapyAct.brand, size: 96, hopOnTap: true)),
                const SizedBox(height: 16),
                Text(
                  AppConstants.appName,
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: AppType.title1,
                    height: 34 / AppType.title1,
                    fontWeight: FontWeight.w700,
                    color: t.ink,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  'Private, end-to-end encrypted messaging',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: AppType.subheadline,
                    height: 22 / AppType.subheadline,
                    color: t.inkSoft,
                  ),
                ),
                const SizedBox(height: 20),
                SettingsGroup(
                  children: [
                    SettingsTile(
                      icon: AppIcons.friendCode,
                      title: 'Version',
                      // G3: flexible, so 200% text wraps instead of overflowing;
                      // Align pins it to the row end (a bare Flexible sat mid-row).
                      trailing: Flexible(
                        child: Align(
                          alignment: AlignmentDirectional.centerEnd,
                          child: versionValue,
                        ),
                      ),
                    ),
                    SettingsTile(
                      icon: AppIcons.documentText,
                      title: 'Open-source licences',
                      trailing: Icon(AppIcons.chevronRight, size: 18, color: t.inkFaint),
                      onTap: () => Navigator.of(context).push(
                        KbPageRoute<void>(
                          builder: (_) => const LicencesScreen(),
                        ),
                      ),
                    ),
                    if (kDebugMode) SelfTestTile(selfTest: widget.selfTest),
                  ],
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 20, 16, 4),
                  child: Text(
                    'Your messages are encrypted end-to-end. '
                    'Only you and the people you talk to can read them.',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: AppType.footnote,
                      height: 18 / AppType.footnote,
                      color: t.inkSoft,
                    ),
                  ),
                ),
              ],
            );
          },
        ),
      ),
    );
  }
}
