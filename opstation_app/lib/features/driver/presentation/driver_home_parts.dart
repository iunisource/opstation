part of 'driver_home_screen.dart';

// ───────────────────────────── top bar ─────────────────────────────

/// Settings, the sync cloud, the greeting with the first name on one line, and SOS alone at the far end.
class _TopBar extends StatelessWidget {
  final String firstName;
  final VoidCallback onSettings;
  const _TopBar({required this.firstName, required this.onSettings});

  @override
  Widget build(BuildContext context) {
    return Container(
      color: DC.card,
      constraints: const BoxConstraints(minHeight: 58),
      padding: const EdgeInsetsDirectional.fromSTEB(4, 4, 8, 4),
      child: Row(
        children: [
          IconButton(
            icon: Icon(Icons.settings, size: 26, color: DC.ink),
            tooltip: 'سیٹنگز / Settings',
            constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
            onPressed: onSettings,
          ),
          const _DriverSyncCloud(),
          const SizedBox(width: 6),
          Expanded(
            child: Row(
              children: [
                Flexible(
                    child: Bi.w('hi', color: DC.ink, urSize: 18, enSize: 12)),
                const SizedBox(width: 6),
                Flexible(
                  child: Text(
                    firstName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                        fontSize: 20,
                        fontWeight: FontWeight.w900,
                        color: DC.ink),
                  ),
                ),
              ],
            ),
          ),
          const DriverSosButton(),
        ],
      ),
    );
  }
}

/// The sync cloud: the same states, count and panel on tap as the shared SyncStatusChip, larger.
class _DriverSyncCloud extends ConsumerWidget {
  const _DriverSyncCloud();

  (IconData, Color, String) _styleFor(SyncStatus s) {
    switch (s.state) {
      case SyncState.synced:
        return (Icons.cloud_done_outlined, AppColors.success, 'Synced');
      case SyncState.syncing:
        return (Icons.cloud_sync_outlined, AppColors.primary, 'Syncing');
      case SyncState.error:
        return (Icons.cloud_off_outlined, AppColors.danger, 'Error');
      case SyncState.offline:
        return (Icons.cloud_off_outlined, AppColors.warningDark, 'Offline');
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final status = ref.watch(syncControllerProvider);
    final (icon, color, _) = _styleFor(status);
    final badge = status.rejectedCount > 0
        ? '!'
        : (status.pendingCount > 0 ? '${status.pendingCount}' : null);
    return InkWell(
      onTap: () => _showPanel(context),
      borderRadius: BorderRadius.circular(26),
      child: SizedBox(
        height: 48,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 6),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 26, color: color),
              if (badge != null) ...[
                const SizedBox(width: 4),
                Text(badge,
                    style: TextStyle(
                        color: color,
                        fontSize: 15,
                        fontWeight: FontWeight.w800)),
              ],
            ],
          ),
        ),
      ),
    );
  }

  void _showPanel(BuildContext context) {
    showDialog<void>(
      context: context,
      builder: (_) => Consumer(
        builder: (context, ref, __) {
          final s = ref.watch(syncControllerProvider);
          final (icon, color, label) = _styleFor(s);
          Widget row(String k, String v) => Padding(
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: Row(
                  children: [
                    SizedBox(
                        width: 100,
                        child: Text(k, style: const TextStyle(fontSize: 13))),
                    Text(v,
                        style: const TextStyle(fontWeight: FontWeight.w600)),
                  ],
                ),
              );
          return AlertDialog(
            title: Row(children: [
              Icon(icon, color: color),
              const SizedBox(width: 8),
              Text(label)
            ]),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                row('Pending', s.pendingCount.toString()),
                row('Rejected', s.rejectedCount.toString()),
                row(
                    'Last synced',
                    s.lastSyncedAt == null
                        ? '—'
                        : TimeOfDay.fromDateTime(s.lastSyncedAt!)
                            .format(context)),
              ],
            ),
            actions: [
              TextButton(
                  onPressed: () => Navigator.of(context).pop(),
                  child: const Text('Close')),
              ElevatedButton.icon(
                onPressed: () {
                  final user = ref.read(authControllerProvider).valueOrNull;
                  ref.read(syncControllerProvider.notifier).refreshNow(
                      orgId: ref.read(orgIdProvider), userId: user?.id);
                  Navigator.of(context).pop();
                },
                icon: const Icon(Icons.refresh, size: 18),
                label: const Text('Retry now'),
              ),
            ],
          );
        },
      ),
    );
  }
}

// ───────────────────────────── notices ─────────────────────────────

/// A black strip with an icon, a word and an arrow.
class _NoticeStrip extends StatelessWidget {
  final IconData icon;
  final String k;
  final VoidCallback onTap;
  const _NoticeStrip(
      {required this.icon, required this.k, required this.onTap});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Material(
        color: DC.black,
        borderRadius: BorderRadius.circular(14),
        child: InkWell(
          borderRadius: BorderRadius.circular(14),
          onTap: onTap,
          child: Container(
            constraints: const BoxConstraints(minHeight: 52),
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
            child: Row(
              children: [
                Icon(icon, size: 28, color: Colors.white),
                const SizedBox(width: 12),
                Expanded(
                    child:
                        Bi.w(k, color: Colors.white, urSize: 18, enSize: 11)),
                const Icon(Icons.chevron_right, size: 28, color: Colors.white),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

Future<void> _openStore(String package) async {
  final market = Uri.parse('market://details?id=$package');
  final web =
      Uri.parse('https://play.google.com/store/apps/details?id=$package');
  try {
    if (!await launchUrl(market, mode: LaunchMode.externalApplication)) {
      await launchUrl(web, mode: LaunchMode.externalApplication);
    }
  } catch (_) {
    await launchUrl(web, mode: LaunchMode.externalApplication);
  }
}

/// On top of the home screen: "Sign in again" and "Update the app" (the same conditions and actions
/// as the shared banners), as black strips.
class _Notices extends ConsumerWidget {
  const _Notices();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final lost = ref.watch(sessionLostProvider).valueOrNull ?? false;
    final need = ref.watch(appUpdateNeededProvider).valueOrNull;
    return Column(
      children: [
        if (lost)
          _NoticeStrip(
            icon: Icons.cloud_off,
            k: 'signin',
            onTap: () => ref.read(authControllerProvider.notifier).signOut(),
          ),
        if (need != null)
          _NoticeStrip(
              icon: Icons.system_update,
              k: 'updateapp',
              onTap: () => _openStore(need.$3)),
      ],
    );
  }
}

/// "Set your own password": a quiet grey row under today's rows (it used to be a black strip on top).
class _PasswordNotice extends ConsumerWidget {
  const _PasswordNotice();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final auth = ref.watch(authControllerProvider).valueOrNull;
    if (auth == null) return const SizedBox.shrink();
    return FutureBuilder(
      future: ref.watch(teamRepositoryProvider).byId(auth.id),
      builder: (context, snap) {
        final u = snap.data;
        if (u == null || !u.passwordTemporary) return const SizedBox.shrink();
        return Padding(
          padding: const EdgeInsets.only(top: 6),
          child: Material(
            color: DC.grey,
            borderRadius: BorderRadius.circular(14),
            child: InkWell(
              borderRadius: BorderRadius.circular(14),
              onTap: () => Navigator.of(context).push(MaterialPageRoute<void>(
                  builder: (_) => const DriverPasswordPage())),
              child: Container(
                constraints: const BoxConstraints(minHeight: 48),
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                child: Row(children: [
                  Icon(Icons.lock_reset, size: 22, color: DC.mute),
                  const SizedBox(width: 10),
                  Expanded(
                      child: Bi.w('setpass',
                          color: DC.mute, urSize: 16, enSize: 11)),
                  Icon(Icons.chevron_right, size: 22, color: DC.mute),
                ]),
              ),
            ),
          ),
        );
      },
    );
  }
}

// ───────────────────────────── the job card ─────────────────────────────

/// A round-cornered label with an icon and a number (deliveries, pickups, cash).
class _CountChip extends StatelessWidget {
  final Color bg;
  final Widget icon;
  final String text;
  final Color fg;
  const _CountChip(
      {required this.bg,
      required this.icon,
      required this.text,
      required this.fg});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration:
          BoxDecoration(color: bg, borderRadius: BorderRadius.circular(14)),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          icon,
          const SizedBox(width: 8),
          LtrText(text,
              style: TextStyle(
                  fontSize: 22, fontWeight: FontWeight.w900, color: fg)),
        ],
      ),
    );
  }
}

String _when(Delivery d) => DateFormat('d MMM · HH:mm').format(d.createdAt);

/// New job: a large blue card with the counts, the cash to take and a large white "Open job" button.
class _NewJobCard extends StatelessWidget {
  final Delivery delivery;
  final VoidCallback onOpen;
  final VoidCallback onListen;
  const _NewJobCard(
      {required this.delivery, required this.onOpen, required this.onListen});

  @override
  Widget build(BuildContext context) {
    final d = delivery;
    final cash = d.cashAmount;
    return Container(
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
          color: DC.blue, borderRadius: BorderRadius.circular(22)),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              TruckIcon( size: 52, color: Colors.white),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Bi.w('newjob', color: Colors.white, urSize: 26, enSize: 14),
                    LtrText(
                      _when(d),
                      style: const TextStyle(
                          fontSize: 14,
                          color: Colors.white70,
                          fontWeight: FontWeight.w600),
                    ),
                  ],
                ),
              ),
            ],
          ),
          if (d.stops.isNotEmpty) ...[
            const SizedBox(height: 10),
            Row(children: [
              const Icon(Icons.flag_outlined, size: 20, color: Colors.white70),
              const SizedBox(width: 8),
              Expanded(
                child: Ltr(
                  child: Text(d.stops.first.customerName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                          fontSize: 16,
                          color: Colors.white,
                          fontWeight: FontWeight.w700)),
                ),
              ),
              SizedBox(
                height: 44,
                child: TextButton.icon(
                  onPressed: onListen,
                  style: TextButton.styleFrom(
                      foregroundColor: Colors.white,
                      backgroundColor: Colors.white24,
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(12))),
                  icon: const Icon(Icons.volume_up, size: 22),
                  label: Bi.w('listen',
                      color: Colors.white, urSize: 16, enSize: 11),
                ),
              ),
            ]),
          ],
          const SizedBox(height: 14),
          Wrap(
            spacing: 10,
            runSpacing: 10,
            children: [
              if (d.deliveryCount > 0)
                _CountChip(
                  bg: Colors.white,
                  fg: DC.blue,
                  icon: TruckIcon(
                      size: 26, color: DC.blue),
                  text: '${d.deliveryCount}',
                ),
              if (d.pickupCount > 0)
                _CountChip(
                  bg: DC.purple,
                  fg: Colors.white,
                  icon: const GoodsIcon(
                      badge: GoodsBadge.pickup,
                      size: 24,
                      color: Colors.white,
                      onDark: true),
                  text: '${d.pickupCount}',
                ),
              if (cash > 0)
                _CountChip(
                  bg: DC.yellow,
                  fg: DC.dk,
                  icon: const Icon(Icons.payments, size: 26, color: DC.dk),
                  text: rs(cash),
                ),
            ],
          ),
          const SizedBox(height: 14),
          SizedBox(
            height: 56,
            child: ElevatedButton(
              onPressed: onOpen,
              style: ElevatedButton.styleFrom(
                backgroundColor: Colors.white,
                foregroundColor: DC.blue,
                shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(16)),
              ),
              child: Bi.w('openjob',
                  color: DC.blue,
                  urSize: 24,
                  enSize: 14,
                  align: TextAlign.center),
            ),
          ),
        ],
      ),
    );
  }
}

/// Job running: a blue card with the same road and three counters as the Job screen and a large
/// "Continue" button. A running free route shows its visits and start time instead.
class _RunningCard extends StatelessWidget {
  final Delivery delivery;
  final VoidCallback onContinue;
  const _RunningCard({required this.delivery, required this.onContinue});

  Widget _stat(IconData icon, String value, String label) => Expanded(
        child: Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
              color: Colors.white, borderRadius: BorderRadius.circular(14)),
          child: Row(
            children: [
              Icon(icon, size: 30, color: DC.blue),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text(value,
                          style: const TextStyle(
                              fontSize: 24,
                              fontWeight: FontWeight.w900,
                              color: DC.dk)),
                    ),
                    Text(label,
                        style: const TextStyle(
                            fontSize: 11,
                            color: Color(0xFF475569),
                            fontWeight: FontWeight.w700)),
                  ],
                ),
              ),
            ],
          ),
        ),
      );

  @override
  Widget build(BuildContext context) {
    final d = delivery;
    String? currentId;
    for (final s in d.stops) {
      if (s.status == DeliveryStopStatus.pending) {
        currentId = s.id;
        break;
      }
    }
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
          color: DC.blue, borderRadius: BorderRadius.circular(22)),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              d.isFreeRoute
                  ? const Icon(Icons.add_road, size: 40, color: Colors.white)
                  : const TruckIcon(size: 40, color: Colors.white),
              const SizedBox(width: 12),
              Expanded(
                  child: Bi.w(d.isFreeRoute ? 'freeroute' : 'jobrunning',
                      color: Colors.white, urSize: 25, enSize: 14)),
            ],
          ),
          const SizedBox(height: 14),
          if (d.isFreeRoute)
            Row(
              children: [
                _stat(Icons.place, '${d.stops.length}',
                    '${urWord('visitsn')} / ${enWord('visitsn')}'),
                const SizedBox(width: 10),
                _stat(
                  Icons.schedule,
                  d.startedAt == null
                      ? '-'
                      : DateFormat('hh:mm a').format(d.startedAt!),
                  '${urWord('startedat')} / ${enWord('startedat')}',
                ),
              ],
            )
          else ...[
            if (d.stops.isNotEmpty) ...[
              JobRoad(
                  stops: d.stops,
                  currentId: currentId,
                  onTap: (_) => onContinue()),
              const SizedBox(height: 10),
            ],
            JobCounters(d: d),
          ],
          const SizedBox(height: 16),
          SizedBox(
            height: 56,
            child: ElevatedButton(
              onPressed: onContinue,
              style: ElevatedButton.styleFrom(
                backgroundColor: Colors.white,
                foregroundColor: DC.blue,
                shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(16)),
              ),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Flexible(
                      child: Bi.w('continue',
                          color: DC.blue,
                          urSize: 24,
                          enSize: 14,
                          align: TextAlign.center)),
                  const SizedBox(width: 8),
                  const Icon(Icons.arrow_forward, size: 28, color: DC.blue),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Another assigned job, under the main card. [locked]: grey with a lock (a job is running); otherwise
/// white and tappable.
class _OtherJobRow extends StatelessWidget {
  final Delivery delivery;
  final bool locked;
  final VoidCallback onTap;
  const _OtherJobRow(
      {required this.delivery, required this.locked, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final d = delivery;
    final fg = locked ? DC.mute : DC.ink;
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Material(
        color: locked ? DC.grey : DC.card,
        borderRadius: BorderRadius.circular(16),
        child: InkWell(
          borderRadius: BorderRadius.circular(16),
          onTap: onTap,
          child: Container(
            constraints: const BoxConstraints(minHeight: 68),
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
            child: Row(
              children: [
                Icon(locked ? Icons.lock : Icons.local_shipping,
                    size: 28, color: locked ? DC.mute : DC.blue),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Wrap(
                        spacing: 10,
                        runSpacing: 2,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          if (d.deliveryCount > 0)
                            Row(mainAxisSize: MainAxisSize.min, children: [
                              TruckIcon( size: 20, color: fg),
                              const SizedBox(width: 4),
                              Text('${d.deliveryCount}',
                                  style: TextStyle(
                                      fontSize: 18,
                                      fontWeight: FontWeight.w900,
                                      color: fg)),
                            ]),
                          if (d.pickupCount > 0)
                            Row(mainAxisSize: MainAxisSize.min, children: [
                              GoodsIcon(
                                  badge: GoodsBadge.pickup,
                                  size: 20,
                                  color: locked ? DC.mute : DC.purple),
                              const SizedBox(width: 4),
                              Text('${d.pickupCount}',
                                  style: TextStyle(
                                      fontSize: 18,
                                      fontWeight: FontWeight.w900,
                                      color: locked ? DC.mute : DC.purple)),
                            ]),
                        ],
                      ),
                      Text(_when(d),
                          style: TextStyle(
                              fontSize: 13,
                              color: DC.mute,
                              fontWeight: FontWeight.w600)),
                    ],
                  ),
                ),
                if (!locked && d.cashAmount > 0) ...[
                  Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                    decoration: BoxDecoration(
                        color: DC.yellow,
                        borderRadius: BorderRadius.circular(8)),
                    child: LtrText(rs(d.cashAmount),
                        style: const TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w900,
                            color: DC.dk)),
                  ),
                  const SizedBox(width: 6),
                ],
                Icon(locked ? Icons.lock_outline : Icons.chevron_right,
                    size: 26, color: DC.mute),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// No route: a low white card, a small grey truck and two short lines.
class _NoJobCard extends StatelessWidget {
  const _NoJobCard();

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      decoration: BoxDecoration(
          color: DC.card, borderRadius: BorderRadius.circular(18)),
      child: Row(
        children: [
          TruckIcon(
              size: 48,
              color:
                  DC.dark ? const Color(0xFF475569) : const Color(0xFFCBD5E1)),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Bi.w('nojob', color: DC.ink, urSize: 20, enSize: 13),
                Bi.w('nojobsub',
                    color: DC.mute,
                    urSize: 15,
                    enSize: 11,
                    bold: false),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

// ───────────────────────────── bottom bar ─────────────────────────────

/// Three buttons, always there: Free route (blue icon), Past routes (black icon), Vehicle problem
/// (grey icon).
class _HomeBar extends StatelessWidget {
  final VoidCallback onFreeRoute;
  final VoidCallback onHistory;
  final VoidCallback onIssue;
  const _HomeBar(
      {required this.onFreeRoute,
      required this.onHistory,
      required this.onIssue});

  Widget _btn(IconData icon, Color iconColor, String k, VoidCallback onTap) =>
      Expanded(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4),
          child: SizedBox(
            height: 66,
            child: OutlinedButton(
              onPressed: onTap,
              style: OutlinedButton.styleFrom(
                backgroundColor: DC.card,
                foregroundColor: DC.ink,
                padding: const EdgeInsets.symmetric(horizontal: 4),
                side: BorderSide(color: DC.line, width: 1.5),
                shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(16)),
              ),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(icon, size: 25, color: iconColor),
                  Bi.w(k,
                      color: DC.ink,
                      urSize: 15,
                      enSize: 10,
                      align: TextAlign.center),
                ],
              ),
            ),
          ),
        ),
      );

  @override
  Widget build(BuildContext context) {
    return Material(
      color: DC.card,
      elevation: 10,
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
          child: Row(
            children: [
              _btn(Icons.add_road, DC.blue, 'freeroute', onFreeRoute),
              _btn(Icons.history, DC.black, 'pastroute', onHistory),
              _btn(Icons.report_problem_outlined, DC.mute, 'vprob', onIssue),
            ],
          ),
        ),
      ),
    );
  }
}

// ───────────────────────────── new route screen ─────────────────────────────

/// A new route arrived: a blue full screen with the truck, the counts and the cash, and one button
/// to open the route. It stays until the button is pressed (back closes it). It rings and reads the
/// load aloud: "نیا روٹ۔ 4 ڈیلیوری، 1 پک اپ، 12,500 روپے کیش۔". No Urdu voice: it only rings; sound
/// switched off: it only vibrates. Pops true when the route is to be opened.
class NewRouteScreen extends ConsumerStatefulWidget {
  final Delivery delivery;
  const NewRouteScreen({super.key, required this.delivery});

  @override
  ConsumerState<NewRouteScreen> createState() => _NewRouteScreenState();
}

class _NewRouteScreenState extends ConsumerState<NewRouteScreen> {
  late final TtsService _tts = ref.read(ttsProvider);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _announce());
  }

  Future<void> _announce() async {
    HapticFeedback.heavyImpact();
    final soundOn = ref.read(soundControllerProvider);
    if (!soundOn) return; // vibrate only
    ref.read(soundControllerProvider.notifier).play(AppSound.routeStart);
    final d = widget.delivery;
    final urdu = ref.read(driverLangProvider) != DriverLang.english;
    final cash = d.cashAmount;
    final text = urdu
        ? '${[
            'نیا روٹ۔',
            [
              if (d.deliveryCount > 0) '${d.deliveryCount} ڈیلیوری',
              if (d.pickupCount > 0) '${d.pickupCount} پک اپ',
              if (cash > 0) '${commas(cash)} روپے کیش',
            ].join('، '),
          ].where((e) => e.isNotEmpty).join(' ')}۔'
        : '${[
            'New route.',
            [
              if (d.deliveryCount > 0) '${d.deliveryCount} deliveries',
              if (d.pickupCount > 0) '${d.pickupCount} pickups',
              if (cash > 0) '${commas(cash)} rupees cash',
            ].join(', '),
          ].where((e) => e.isNotEmpty).join(' ')}.';
    await Future<void>.delayed(const Duration(milliseconds: 900)); // after the ring
    if (!mounted) return;
    try {
      // Urdu only with an Urdu voice: without one nothing is read.
      await _tts.speak(text,
          lang: urdu ? 'ur-PK' : 'en-US', strict: urdu, force: true);
    } catch (_) {}
  }

  @override
  void dispose() {
    _tts.stop();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    DC.sync(context);
    final d = widget.delivery;
    final cash = d.cashAmount;
    return DriverScope(
      child: DriverDir(
        child: Scaffold(
          backgroundColor: DC.blue,
          body: SafeArea(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Column(
                children: [
                  Align(
                    alignment: AlignmentDirectional.centerStart,
                    child: IconButton(
                      icon: const Icon(Icons.arrow_back,
                          size: 26, color: Colors.white),
                      constraints:
                          const BoxConstraints(minWidth: 48, minHeight: 48),
                      onPressed: () => Navigator.of(context).pop(false),
                    ),
                  ),
                  const Spacer(),
                  const TruckIcon(size: 96, color: Colors.white),
                  const SizedBox(height: 16),
                  Bi.w('newjobin',
                      color: Colors.white,
                      urSize: 34,
                      enSize: 18,
                      align: TextAlign.center),
                  const SizedBox(height: 22),
                  Wrap(
                    alignment: WrapAlignment.center,
                    spacing: 10,
                    runSpacing: 10,
                    children: [
                      if (d.deliveryCount > 0)
                        _CountChip(
                          bg: Colors.white,
                          fg: DC.blue,
                          icon: const TruckIcon(size: 24, color: DC.blue),
                          text: '${d.deliveryCount}',
                        ),
                      if (d.pickupCount > 0)
                        _CountChip(
                          bg: DC.purple,
                          fg: Colors.white,
                          icon: const GoodsIcon(
                              badge: GoodsBadge.pickup,
                              size: 24,
                              color: Colors.white,
                              onDark: true),
                          text: '${d.pickupCount}',
                        ),
                      if (cash > 0)
                        _CountChip(
                          bg: DC.yellow,
                          fg: DC.dk,
                          icon: const Icon(Icons.payments,
                              size: 24, color: DC.dk),
                          text: rs(cash),
                        ),
                    ],
                  ),
                  const Spacer(),
                  SizedBox(
                    width: double.infinity,
                    height: 60,
                    child: ElevatedButton(
                      onPressed: () => Navigator.of(context).pop(true),
                      style: ElevatedButton.styleFrom(
                        backgroundColor: Colors.white,
                        foregroundColor: DC.blue,
                        shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(18)),
                      ),
                      child: Bi.w('openjob',
                          color: DC.blue,
                          urSize: 24,
                          enSize: 14,
                          align: TextAlign.center),
                    ),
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
