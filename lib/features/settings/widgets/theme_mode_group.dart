import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/theme/app_icons.dart';
import '../../../core/widgets/app_toast.dart';
import '../../../core/widgets/check_disc.dart';
import '../../../core/widgets/settings_tile.dart';
import '../providers/theme_provider.dart';

/// Registry R16: the three theme rows and the black switch (Settings, restore
/// wait). The R9 header stays with the caller.
class ThemeModeGroup extends ConsumerWidget {
  const ThemeModeGroup({super.key});

  Future<void> _save(BuildContext context, Future<void> Function() write) async {
    try {
      await write();
    } catch (e) {
      debugPrint('[Settings] theme write failed: $e');
      if (context.mounted) {
        showToast(context, "Couldn't change the theme. Try again.",
            error: true);
      }
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final current =
        ref.watch(themeModeProvider).valueOrNull ?? AppThemeMode.system;
    final black = ref.watch(blackThemeProvider).valueOrNull ?? false;
    final theme = ref.read(themeControllerProvider);
    void setBlack(bool on) => _save(context, () => theme.setBlack(on));
    return Column(
      children: [
        SettingsGroup(children: [
          for (final mode in AppThemeMode.values)
            Semantics(
              selected: mode == current,
              inMutuallyExclusiveGroup: true,
              child: SettingsTile(
                icon: mode.icon,
                title: mode.label,
                trailing: CheckDisc(selected: mode == current),
                onTap: () => _save(context, () => theme.setTheme(mode)),
              ),
            ),
        ]),
        const SizedBox(height: 12),
        SettingsGroup(children: [
          SettingsTile(
            icon: AppIcons.themeBlack,
            title: 'Black background',
            subtitle: 'Pure black whenever the app is dark',
            trailing: Switch(value: black, onChanged: setBlack),
            onTap: () => setBlack(!black),
          ),
        ]),
      ],
    );
  }
}
