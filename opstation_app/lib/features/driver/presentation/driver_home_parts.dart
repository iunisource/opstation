part of 'driver_home_screen.dart';

// ───────────────────────────── top bar ─────────────────────────────

/// "السلام علیکم" with the driver's first name, the sync cloud and the settings button.
class _TopBar extends StatelessWidget {
  final String firstName;
  final VoidCallback onSettings;
  const _TopBar({required this.firstName, required this.onSettings});

  @override
  Widget build(BuildContext context) {
    return Container(
      color: DC.card,
      padding: const EdgeInsets.fromLTRB(16, 6, 8, 6),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Bi.w('hi', color: DC.ink, urSize: 22, enSize: 12),
                Text(
                  firstName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                      fontSize: 24, fontWeight: FontWeight.w900, color: DC.ink),
                ),
              ],
            ),
          ),
          const DriverSosButton(),
          const _DriverSyncCloud(),
          IconButton(
            icon: Icon(Icons.settings, size: 30, color: DC.ink),
            tooltip: 'سیٹنگز / Settings',
            constraints: const BoxConstraints(minWidth: 52, minHeight: 52),
            onPressed: onSettings,
          ),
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
        height: 52,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 30, color: color),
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
            constraints: const BoxConstraints(minHeight: 60),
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

/// Temporary password, signed out of the server, update needed: the same conditions and actions as the
/// shared banners, shown as black strips.
class _Notices extends ConsumerWidget {
  const _Notices();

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

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final auth = ref.watch(authControllerProvider).valueOrNull;
    final lost = ref.watch(sessionLostProvider).valueOrNull ?? false;
    final need = ref.watch(appUpdateNeededProvider).valueOrNull;
    return Column(
      children: [
        if (auth != null)
          FutureBuilder(
            future: ref.watch(teamRepositoryProvider).byId(auth.id),
            builder: (context, snap) {
              final u = snap.data;
              if (u == null || !u.passwordTemporary)
                return const SizedBox.shrink();
              return _NoticeStrip(
                  icon: Icons.lock_reset,
                  k: 'setpass',
                  onTap: () => context.push('/account/password'));
            },
          ),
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
          Text(text,
              style: TextStyle(
                  fontSize: 24, fontWeight: FontWeight.w900, color: fg)),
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
  const _NewJobCard({required this.delivery, required this.onOpen});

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
              const Icon(Icons.local_shipping, size: 52, color: Colors.white),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Bi.w('newjob', color: Colors.white, urSize: 26, enSize: 14),
                    Text(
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
          const SizedBox(height: 14),
          Wrap(
            spacing: 10,
            runSpacing: 10,
            children: [
              if (d.deliveryCount > 0)
                _CountChip(
                  bg: Colors.white,
                  fg: DC.blue,
                  icon: const Icon(Icons.local_shipping,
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
          const SizedBox(height: 16),
          SizedBox(
            height: 68,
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
              Icon(d.isFreeRoute ? Icons.add_road : Icons.local_shipping,
                  size: 46, color: Colors.white),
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
            height: 68,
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
                              Icon(Icons.local_shipping, size: 20, color: fg),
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
                    child: Text(rs(d.cashAmount),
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

/// No job: a white card with a large grey truck.
class _NoJobCard extends StatelessWidget {
  const _NoJobCard();

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 28),
      decoration: BoxDecoration(
          color: DC.card, borderRadius: BorderRadius.circular(22)),
      child: Column(
        children: [
          Icon(Icons.local_shipping,
              size: 110,
              color:
                  DC.dark ? const Color(0xFF475569) : const Color(0xFFCBD5E1)),
          const SizedBox(height: 10),
          Bi.w('nojob',
              color: DC.ink, urSize: 24, enSize: 14, align: TextAlign.center),
          const SizedBox(height: 4),
          Bi.w('nojobsub',
              color: DC.mute,
              urSize: 17,
              enSize: 12,
              bold: false,
              align: TextAlign.center),
        ],
      ),
    );
  }
}

// ───────────────────────────── last 7 days ─────────────────────────────

/// One job in the last 7 days: date and time, a green box with the delivered count, a red box with
/// the not-done count (each left out when 0) and the cash in yellow. A free route shows its visits; a
/// cancelled job is grey. One tap opens the job.
class _HistoryRow extends StatelessWidget {
  final Delivery delivery;
  final VoidCallback onTap;
  const _HistoryRow({required this.delivery, required this.onTap});

  Widget _box(Color bg, Widget icon, String text, Color fg) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
        decoration:
            BoxDecoration(color: bg, borderRadius: BorderRadius.circular(10)),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            icon,
            const SizedBox(width: 5),
            Text(text,
                style: TextStyle(
                    fontSize: 17, fontWeight: FontWeight.w900, color: fg)),
          ],
        ),
      );

  @override
  Widget build(BuildContext context) {
    final d = delivery;
    final cancelled = d.status == DeliveryStatus.cancelled;
    final when = d.completedAt ?? d.createdAt;
    final pickupsOnly = !d.hasDeliveries;
    final cash = d.cashCollected;
    Widget right;
    if (cancelled) {
      right = Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.cancel, size: 24, color: DC.mute),
          const SizedBox(width: 6),
          Bi.w('cancelled',
              color: DC.mute, urSize: 16, enSize: 11, shrink: false),
        ],
      );
    } else if (d.isFreeRoute) {
      right = Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.add_road, size: 26, color: DC.ink),
          const SizedBox(width: 6),
          Text('${d.stops.length}',
              style: TextStyle(
                  fontSize: 19, fontWeight: FontWeight.w900, color: DC.ink)),
        ],
      );
    } else {
      right = Wrap(
        spacing: 6,
        runSpacing: 6,
        alignment: WrapAlignment.end,
        children: [
          if (d.deliveredCount > 0)
            _box(
              DC.green,
              GoodsIcon(
                  badge: pickupsOnly ? GoodsBadge.pickup : GoodsBadge.delivered,
                  size: 20,
                  color: Colors.white,
                  onDark: true),
              '${d.deliveredCount}',
              Colors.white,
            ),
          if (d.failedCount > 0)
            _box(
                DC.red,
                const GoodsIcon(
                    badge: GoodsBadge.notDone,
                    size: 20,
                    color: Colors.white,
                    onDark: true),
                '${d.failedCount}',
                Colors.white),
          if (cash > 0)
            _box(DC.yellow, const Icon(Icons.payments, size: 20, color: DC.dk),
                rs(cash), DC.dk),
        ],
      );
    }
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Material(
        color: cancelled ? DC.grey : DC.card,
        borderRadius: BorderRadius.circular(16),
        child: InkWell(
          borderRadius: BorderRadius.circular(16),
          onTap: onTap,
          child: Container(
            constraints: const BoxConstraints(minHeight: 64),
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
            child: Row(
              children: [
                SizedBox(
                  width: 84,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(DateFormat('d MMM').format(when),
                          style: TextStyle(
                              fontSize: 16,
                              fontWeight: FontWeight.w800,
                              color: DC.ink)),
                      Text(DateFormat('HH:mm').format(when),
                          style: TextStyle(
                              fontSize: 13,
                              color: DC.mute,
                              fontWeight: FontWeight.w600)),
                    ],
                  ),
                ),
                Expanded(
                    child:
                        Align(alignment: Alignment.centerRight, child: right)),
                const SizedBox(width: 4),
                Icon(Icons.chevron_right, size: 26, color: DC.mute),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

// ───────────────────────────── bottom bar ─────────────────────────────

/// Three large buttons, always there: Free route, History, Reports.
class _HomeBar extends StatelessWidget {
  final VoidCallback onFreeRoute;
  final VoidCallback onHistory;
  final VoidCallback onReports;
  const _HomeBar(
      {required this.onFreeRoute,
      required this.onHistory,
      required this.onReports});

  Widget _btn(IconData icon, String k, VoidCallback onTap) => Expanded(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4),
          child: SizedBox(
            height: 76,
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
                  Icon(icon, size: 30, color: DC.ink),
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
              _btn(Icons.add_road, 'freeroute', onFreeRoute),
              _btn(Icons.history, 'history', onHistory),
              _btn(Icons.picture_as_pdf, 'reports', onReports),
            ],
          ),
        ),
      ),
    );
  }
}

/// "Report a vehicle issue": a row under the job card on the home screen.
class _IssueRow extends StatelessWidget {
  const _IssueRow();

  @override
  Widget build(BuildContext context) {
    return Material(
      color: DC.card,
      borderRadius: BorderRadius.circular(16),
      child: InkWell(
        borderRadius: BorderRadius.circular(16),
        onTap: () => Navigator.of(context).push(
            MaterialPageRoute<void>(builder: (_) => const DriverIssuePage())),
        child: Container(
          constraints: const BoxConstraints(minHeight: 64),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
          child: Row(
            children: [
              const Icon(Icons.report_problem_outlined,
                  size: 30, color: DC.red),
              const SizedBox(width: 12),
              Expanded(
                  child: Bi.w('reportissue',
                      color: DC.ink, urSize: 19, enSize: 11)),
              Icon(Icons.chevron_right, color: DC.mute),
            ],
          ),
        ),
      ),
    );
  }
}
