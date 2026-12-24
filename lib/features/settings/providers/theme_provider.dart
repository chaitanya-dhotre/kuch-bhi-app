import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/constants/app_strings.dart';
import '../../../core/theme/app_icons.dart';
import '../../../data/local/database/app_database.dart';

/// App theme options. Pure black is a switch of its own ([blackThemeProvider]).
enum AppThemeMode { system, light, dark }

const _kThemeKey = 'app_theme_mode';
const _kBlackKey = 'app_theme_black';

/// Until 2026-12-24 black was a fourth theme. Phones that chose it still have
/// this value: it reads as Dark with the switch on.
const _kOldBlack = 'amoled';

extension AppThemeModeX on AppThemeMode {
  String get storageValue => name;

  static AppThemeMode fromStorage(String? v) {
    if (v == _kOldBlack) return AppThemeMode.dark;
    return AppThemeMode.values.firstWhere(
      (e) => e.name == v,
      orElse: () => AppThemeMode.system,
    );
  }

  String get label => switch (this) {
        AppThemeMode.system => kSystemDefaultLabel,
        AppThemeMode.light  => 'Light',
        AppThemeMode.dark   => 'Dark',
      };

  IconData get icon => switch (this) {
        AppThemeMode.system => AppIcons.themeAuto,
        AppThemeMode.light  => AppIcons.themeLight,
        AppThemeMode.dark   => AppIcons.themeDark,
      };
}

/// Reactive theme mode, persisted in Drift (AppSettingsTable).
final themeModeProvider =
    StreamProvider<AppThemeMode>((ref) {
  final db = ref.watch(appDatabaseProvider);
  return db.settingsDao
      .watchSetting(_kThemeKey)
      .map(AppThemeModeX.fromStorage);
});

/// Whether the app is pure black whenever it is dark, by choice or because
/// the phone is.
final blackThemeProvider = StreamProvider<bool>((ref) {
  final dao = ref.watch(appDatabaseProvider).settingsDao;
  return dao.watchSetting(_kBlackKey).asyncMap(
    (v) async => v != null
        ? v == 'true'
        : await dao.getSetting(_kThemeKey) == _kOldBlack,
  );
});

/// Controller to change + persist the theme.
final themeControllerProvider = Provider<ThemeController>((ref) {
  return ThemeController(ref.read(appDatabaseProvider));
});

class ThemeController {
  ThemeController(this._db);
  final AppDatabase _db;

  Future<void> setTheme(AppThemeMode mode) async {
    final dao = _db.settingsDao;
    // Overwriting the old value would lose that the phone was on black.
    if (await dao.getSetting(_kThemeKey) == _kOldBlack &&
        await dao.getSetting(_kBlackKey) == null) {
      await setBlack(true);
    }
    await dao.setSetting(_kThemeKey, mode.storageValue);
  }

  Future<void> setBlack(bool on) =>
      _db.settingsDao.setSetting(_kBlackKey, '$on');

  Future<AppThemeMode> current() async {
    final v = await _db.settingsDao.getSetting(_kThemeKey);
    return AppThemeModeX.fromStorage(v);
  }
}
