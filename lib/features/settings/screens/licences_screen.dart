import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../../../core/theme/app_icons.dart';
import '../../../core/theme/app_type.dart';
import '../../../core/theme/tokens.dart';
import '../../../core/widgets/busy_spinner.dart';
import '../../../core/widgets/floating.dart';
import '../../../core/theme/page_motion.dart';

typedef _Package = ({String name, List<LicenseEntry> licences});

String _count(int n) => n == 1 ? '1 licence' : '$n licences';

/// The licences of everything the app is built with, a row for each package.
/// Flutter's own page brings its own app bar, so this one stands in for it.
class LicencesScreen extends StatefulWidget {
  const LicencesScreen({super.key});

  @override
  State<LicencesScreen> createState() => _LicencesScreenState();
}

class _LicencesScreenState extends State<LicencesScreen> {
  late final Future<List<_Package>> _packages = _load();

  static Future<List<_Package>> _load() async {
    final byName = <String, List<LicenseEntry>>{};
    await for (final entry in LicenseRegistry.licenses) {
      for (final name in entry.packages) {
        (byName[name] ??= []).add(entry);
      }
    }
    return [
      for (final MapEntry(key: name, value: licences) in byName.entries)
        (name: name, licences: licences),
    ]..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
  }

  void _open(_Package package) => Navigator.of(
    context,
  ).push(KbPageRoute<void>(builder: (_) => _LicenceScreen(package)));

  @override
  Widget build(BuildContext context) {
    final t = context.t;
    return Scaffold(
      backgroundColor: t.bg,
      body: FloatingPage(
        title: 'Open-source licences',
        child: FutureBuilder(
          future: _packages,
          builder: (context, snap) {
            final packages = snap.data;
            if (packages == null) return const Center(child: BusySpinner());
            return CustomScrollView(
              slivers: [
                const SliverToBoxAdapter(child: TopRoom()),
                SliverPadding(
                  padding: EdgeInsets.fromLTRB(
                    12,
                    8,
                    12,
                    24 + MediaQuery.paddingOf(context).bottom,
                  ),
                  // One card, like in Settings, but only what shows is built.
                  sliver: DecoratedSliver(
                    decoration: BoxDecoration(
                      color: t.surface,
                      borderRadius: BorderRadius.circular(
                        WarmPopTokens.radiusMd,
                      ),
                    ),
                    sliver: SliverList.separated(
                      itemCount: packages.length,
                      separatorBuilder: (_, _) =>
                          Divider(height: 1, thickness: 1, color: t.line),
                      itemBuilder: (_, i) =>
                          _PackageRow(packages[i], onTap: _open),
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

class _PackageRow extends StatelessWidget {
  const _PackageRow(this.package, {required this.onTap});

  final _Package package;
  final ValueChanged<_Package> onTap;

  @override
  Widget build(BuildContext context) {
    final t = context.t;
    return Material(
      type: MaterialType.transparency,
      child: InkWell(
        borderRadius: BorderRadius.circular(WarmPopTokens.radiusMd),
        onTap: () => onTap(package),
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 56),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        package.name,
                        style: TextStyle(
                          fontSize: AppType.body,
                          height: 22 / AppType.body,
                          fontWeight: FontWeight.w600,
                          color: t.ink,
                        ),
                      ),
                      Text(
                        _count(package.licences.length),
                        style: TextStyle(
                          fontSize: AppType.footnote,
                          height: 18 / AppType.footnote,
                          color: t.inkSoft,
                        ),
                      ),
                    ],
                  ),
                ),
                Icon(AppIcons.chevronRight, size: 18, color: t.inkFaint),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// The texts of one package's licences, a line between two of them.
class _LicenceScreen extends StatelessWidget {
  _LicenceScreen(this.package)
    : _lines = [
        for (final (i, licence) in package.licences.indexed) ...[
          if (i > 0) null,
          ...licence.paragraphs,
        ],
      ];

  final _Package package;
  final List<LicenseParagraph?> _lines;

  @override
  Widget build(BuildContext context) {
    final t = context.t;
    return Scaffold(
      backgroundColor: t.bg,
      body: FloatingPage(
        title: package.name,
        subtitle: _count(package.licences.length),
        child: Builder(
          builder: (context) {
            final room = MediaQuery.paddingOf(context);
            return ListView.builder(
              padding: EdgeInsets.fromLTRB(
                16,
                room.top + 8,
                16,
                24 + room.bottom,
              ),
              itemCount: _lines.length,
              itemBuilder: (_, i) {
                final line = _lines[i];
                if (line == null) {
                  return Divider(height: 33, thickness: 1, color: t.line);
                }
                final centred = line.indent == LicenseParagraph.centeredIndent;
                return Padding(
                  padding: EdgeInsetsDirectional.only(
                    start: centred ? 0 : 16.0 * line.indent,
                    bottom: 12,
                  ),
                  child: Text(
                    line.text,
                    textAlign: centred ? TextAlign.center : TextAlign.start,
                    style: TextStyle(
                      fontSize: AppType.footnote,
                      height: 18 / AppType.footnote,
                      fontWeight: centred ? FontWeight.w600 : FontWeight.w400,
                      color: t.ink,
                    ),
                  ),
                );
              },
            );
          },
        ),
      ),
    );
  }
}
