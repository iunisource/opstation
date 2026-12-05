import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../core/database/app_database_provider.dart';
import '../../features/auth/providers/auth_controller.dart' show authControllerProvider;

/// (installed version label, minimum build, package name) when this phone's
/// app is older than the org's minimum (Admin Settings → "Ask old apps to
/// update", org.app_update_banner + org.app_min_build). Null = nothing to show.
/// Settings are per organization and kept current by OrgConfigSync.
final appUpdateNeededProvider = FutureProvider<(String, int, String)?>((ref) async {
  try {
    final db = ref.watch(appDatabaseProvider);
    if ((await db.getConfig('org.app_update_banner'))?.trim() != 'true') return null;
    final min = int.tryParse((await db.getConfig('org.app_min_build') ?? '').trim()) ?? 0;
    if (min <= 0) return null;
    final p = await PackageInfo.fromPlatform();
    final build = int.tryParse(p.buildNumber) ?? 0;
    if (build <= 0 || build >= min) return null;
    return ('${p.version} (${p.buildNumber})', min, p.packageName);
  } catch (_) {
    return null;
  }
});

/// True while this phone has NO server login. The app still looks signed in and
/// keeps working from the phone's own copy, but nothing is sent to the server
/// (every request is refused), so the person must sign in again.
final sessionLostProvider = StreamProvider<bool>((ref) async* {
  final auth = Supabase.instance.client.auth;
  yield auth.currentSession == null;
  await for (final e in auth.onAuthStateChange) {
    if (e.session != null) {
      yield false;
      continue;
    }
    // Signing out clears the session a moment before the screen changes.
    // Only warn if it is still gone after a few seconds.
    await Future.delayed(const Duration(seconds: 3));
    yield auth.currentSession == null;
  }
});

/// Banners on the home screens: "your phone is not signed in to the server"
/// (red) and "Please update Opstation" (orange). Warnings only.
class UpdateAppBanner extends ConsumerWidget {
  final EdgeInsetsGeometry padding;
  const UpdateAppBanner({super.key, this.padding = EdgeInsets.zero});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final lost = ref.watch(sessionLostProvider).valueOrNull ?? false;
    final need = ref.watch(appUpdateNeededProvider).valueOrNull;
    if (!lost && need == null) return const SizedBox.shrink();
    return Padding(
      padding: padding,
      child: Column(children: [
        if (lost) _sessionLostCard(ref),
        if (lost && need != null) const SizedBox(height: 8),
        if (need != null) _updateCard(need),
      ]),
    );
  }

  Widget _sessionLostCard(WidgetRef ref) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: const Color(0xFFFEE2E2),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: const Color(0xFFFCA5A5)),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        const Row(children: [
          Icon(Icons.cloud_off_outlined, color: Color(0xFFB91C1C), size: 20),
          SizedBox(width: 8),
          Expanded(
            child: Text('Not signed in to the server',
                style: TextStyle(fontWeight: FontWeight.w800, color: Color(0xFF7F1D1D))),
          ),
        ]),
        const SizedBox(height: 4),
        const Text(
          'Your work is saved on this phone, but it is NOT being sent to the server. '
          'Sign in again to send it.',
          style: TextStyle(fontSize: 12.5, color: Color(0xFF7F1D1D)),
        ),
        const SizedBox(height: 8),
        FilledButton.icon(
          style: FilledButton.styleFrom(backgroundColor: const Color(0xFFB91C1C)),
          onPressed: () => ref.read(authControllerProvider.notifier).signOut(),
          icon: const Icon(Icons.login, size: 18),
          label: const Text('Sign in again'),
        ),
      ]),
    );
  }

  Widget _updateCard((String, int, String) need) {
    return Container(
        width: double.infinity,
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: const Color(0xFFFFF7ED),
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: const Color(0xFFFDBA74)),
        ),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Row(children: [
            Icon(Icons.system_update_outlined, color: Color(0xFFC2410C), size: 20),
            SizedBox(width: 8),
            Expanded(
              child: Text('Please update Opstation',
                  style: TextStyle(fontWeight: FontWeight.w800, color: Color(0xFF9A3412))),
            ),
          ]),
          const SizedBox(height: 4),
          Text(
            'You are on version ${need.$1}. Your company needs build ${need.$2} or newer so that reports and '
            'features work correctly.',
            style: const TextStyle(fontSize: 12.5, color: Color(0xFF7C2D12)),
          ),
          const SizedBox(height: 8),
          FilledButton.icon(
            style: FilledButton.styleFrom(backgroundColor: const Color(0xFFEA580C)),
            onPressed: () async {
              final market = Uri.parse('market://details?id=${need.$3}');
              final web = Uri.parse('https://play.google.com/store/apps/details?id=${need.$3}');
              try {
                if (!await launchUrl(market, mode: LaunchMode.externalApplication)) {
                  await launchUrl(web, mode: LaunchMode.externalApplication);
                }
              } catch (_) {
                await launchUrl(web, mode: LaunchMode.externalApplication);
              }
            },
            icon: const Icon(Icons.shop_outlined, size: 18),
            label: const Text('Update on Play Store'),
          ),
        ]),
    );
  }
}
