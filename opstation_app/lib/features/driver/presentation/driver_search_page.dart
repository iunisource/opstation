part of 'delivery_execution_screen.dart';

/// Search the stops of this job: a full page with the keyboard ready. Matches any part of the shop
/// name, the customer code, the address or the invoice number (upper / lower case ignored), or the
/// stop number. Works on the stops already on the phone, so it works offline.
/// A tap returns the stop; the Job screen decides what to do with it.
class _SearchPage extends StatefulWidget {
  final Delivery delivery;
  final Map<String, Customer> customers;
  final int Function(DeliveryStop) numberOf;
  const _SearchPage({
    required this.delivery,
    required this.customers,
    required this.numberOf,
  });

  @override
  State<_SearchPage> createState() => _SearchPageState();
}

class _SearchPageState extends State<_SearchPage> {
  final _ctl = TextEditingController();
  String _q = '';

  @override
  void dispose() {
    _ctl.dispose();
    super.dispose();
  }

  bool _match(DeliveryStop s, String q) {
    final c = widget.customers[s.customerId];
    final fields = [
      s.customerName,
      s.customerCode,
      c?.address ?? '',
      s.soInvoiceNumber ?? '',
    ];
    if (fields.any((f) => f.toLowerCase().contains(q))) return true;
    return '${widget.numberOf(s)}' == q; // the stop number
  }

  @override
  Widget build(BuildContext context) {
    DC.sync(context);
    final q = _q.trim().toLowerCase();
    final stops = [
      for (final s in widget.delivery.stops)
        if (q.isEmpty || _match(s, q)) s,
    ];
    return DriverScope(
      child: DriverDir(child: Scaffold(
          backgroundColor: DC.bg,
          appBar: AppBar(
            backgroundColor: DC.card,
            foregroundColor: DC.ink,
            surfaceTintColor: DC.card,
            toolbarHeight: 58,
            leading: const BackButton(),
            title: TextField(
              controller: _ctl,
              autofocus: true,
              textInputAction: TextInputAction.search,
              onChanged: (v) => setState(() => _q = v),
              style: TextStyle(
                fontSize: 19,
                color: DC.ink,
                fontWeight: FontWeight.w700,
              ),
              decoration: InputDecoration(
                border: InputBorder.none,
                hint: Bi.w('searchhint',
                    color: DC.mute, urSize: 16, enSize: 11, bold: false),
                suffixIcon: _q.isEmpty
                    ? null
                    : IconButton(
                        icon: Icon(Icons.close, color: DC.ink),
                        constraints: const BoxConstraints(
                          minWidth: 48,
                          minHeight: 48,
                        ),
                        onPressed: () {
                          _ctl.clear();
                          setState(() => _q = '');
                        },
                      ),
              ),
            ),
          ),
          body: stops.isEmpty
              ? Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.search_off, size: 72, color: DC.mute),
                      const SizedBox(height: 8),
                      Bi.w('notfound',
                          color: DC.ink,
                          urSize: 24,
                          enSize: 14,
                          align: TextAlign.center),
                    ],
                  ),
                )
              : ListView(
                  keyboardDismissBehavior:
                      ScrollViewKeyboardDismissBehavior.onDrag,
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
                  children: [
                    for (final s in stops)
                      if (s.status == DeliveryStopStatus.pending)
                        _CompactRow(
                          stop: s,
                          number: widget.numberOf(s),
                          onTap: () => Navigator.of(context).pop(s),
                        )
                      else
                        _FinishedRow(
                          stop: s,
                          number: widget.numberOf(s),
                          onTap: () => Navigator.of(context).pop(s),
                        ),
                  ],
                ),
        ),
      ),
    );
  }
}
