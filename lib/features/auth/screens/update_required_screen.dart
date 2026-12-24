import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../../core/constants/app_strings.dart';
import '../../../core/theme/app_type.dart';
import '../../../core/theme/tokens.dart';
import '../../../core/widgets/app_button.dart';
import '../../../services/app_config_service.dart';
import '../widgets/auth_ui.dart';

/// Signal P1 version gate (signal-protocol.md §10): this build is below the
/// highest `min_version_code` the phone has seen. Nothing else in the app is
/// reachable from here: the router sends every location to it.
class UpdateRequiredScreen extends ConsumerWidget {
  const UpdateRequiredScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = context.t;
    final text = ref.watch(appConfigProvider).updateText.trim();
    return PopScope(
      canPop: false,
      child: Scaffold(
        backgroundColor: t.bg,
        body: SafeArea(
          child: Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const AuthTitle(kUpdateRequiredTitle),
                  if (text.isNotEmpty) ...[
                    const SizedBox(height: 12),
                    Text(
                      text,
                      textAlign: TextAlign.center,
                      style: TextStyle(color: t.inkSoft, fontSize: AppType.subheadline),
                    ),
                  ],
                  const SizedBox(height: 24),
                  AppButton(
                    key: const ValueKey('update-required-get'),
                    expanded: true,
                    onPressed: () => launchUrl(
                      Uri.parse(kUpdateUrl),
                      mode: LaunchMode.externalApplication,
                    ),
                    child: const Text(kUpdateRequiredButton),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
