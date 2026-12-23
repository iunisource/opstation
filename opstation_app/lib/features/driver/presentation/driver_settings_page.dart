import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/services/sound_controller.dart';
import '../../../core/theme/theme_controller.dart';
import '../../auth/providers/auth_controller.dart';
import '../ui/driver_colors.dart';
import '../ui/driver_i18n.dart';
import 'driver_language_page.dart';

/// The driver's settings: language (the three-choice page), sound, dark mode and sign out.
/// Same actions as the shared header buttons: they call the same providers.
class DriverSettingsPage extends ConsumerWidget {
  const DriverSettingsPage({super.key});

  Widget _row({
    required IconData icon,
    required String k,
    required Widget trailing,
    required VoidCallback onTap,
    Color? iconColor,
  }) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Material(
        color: DC.card,
        borderRadius: BorderRadius.circular(16),
        child: InkWell(
          borderRadius: BorderRadius.circular(16),
          onTap: onTap,
          child: Container(
            constraints: const BoxConstraints(minHeight: 76),
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            child: Row(
              children: [
                Icon(icon, size: 32, color: iconColor ?? DC.ink),
                const SizedBox(width: 16),
                Expanded(child: Bi.w(k, color: iconColor ?? DC.ink, urSize: 22, enSize: 13)),
                const SizedBox(width: 8),
                trailing,
              ],
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    DC.sync(context);
    final lang = ref.watch(driverLangProvider);
    final soundOn = ref.watch(soundControllerProvider);
    final dark = ref.watch(themeControllerProvider) == ThemeMode.dark;
    final langName = switch (lang) {
      DriverLang.both => 'اردو + English',
      DriverLang.urdu => 'اردو',
      DriverLang.english => 'English',
    };
    return DriverScope(
      child: Directionality(
        textDirection: TextDirection.ltr,
        child: Scaffold(
          backgroundColor: DC.bg,
          appBar: AppBar(
            backgroundColor: DC.card,
            foregroundColor: DC.ink,
            surfaceTintColor: DC.card,
            toolbarHeight: 68,
            leading: const BackButton(),
            title: Bi.w('settings', color: DC.ink, urSize: 22, enSize: 12),
          ),
          body: ListView(
            padding: const EdgeInsets.fromLTRB(16, 14, 16, 24),
            children: [
              _row(
                icon: Icons.translate,
                k: 'language',
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      langName,
                      style: TextStyle(
                        fontFamily: lang == DriverLang.english ? null : kUrduFont,
                        fontSize: 15,
                        fontWeight: FontWeight.w700,
                        color: DC.mute,
                      ),
                    ),
                    Icon(Icons.chevron_right, size: 28, color: DC.mute),
                  ],
                ),
                onTap: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(builder: (_) => const DriverLanguagePage()),
                ),
              ),
              _row(
                icon: soundOn ? Icons.volume_up : Icons.volume_off,
                k: 'sound',
                trailing: Transform.scale(
                  scale: 1.25,
                  child: Switch(
                    value: soundOn,
                    onChanged: (_) => ref.read(soundControllerProvider.notifier).toggle(),
                  ),
                ),
                onTap: () => ref.read(soundControllerProvider.notifier).toggle(),
              ),
              _row(
                icon: dark ? Icons.dark_mode : Icons.light_mode,
                k: 'darkmode',
                trailing: Transform.scale(
                  scale: 1.25,
                  child: Switch(
                    value: dark,
                    onChanged: (_) => ref.read(themeControllerProvider.notifier).toggle(),
                  ),
                ),
                onTap: () => ref.read(themeControllerProvider.notifier).toggle(),
              ),
              _row(
                icon: Icons.logout,
                k: 'signout',
                iconColor: DC.red,
                trailing: const SizedBox(width: 4),
                onTap: () {
                  // Close this page first, then sign out (the same call as before).
                  final auth = ref.read(authControllerProvider.notifier);
                  Navigator.of(context).pop();
                  auth.signOut();
                },
              ),
            ],
          ),
        ),
      ),
    );
  }
}
