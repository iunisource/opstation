import '../search/text_search.dart';

/// The Delivery Orders list filter: search text, the supervision pills (only when the
/// supervise flow is on) and the status pill. One place decides what is in the list,
/// so the number on a status pill is exactly what you get when you tap it.
class DoListFilter {
  const DoListFilter({this.status = 'all', this.search = '', this.supFlow = false, this.sup = 'all'});

  /// all | draft | saved (shown as "Invoice pending") | partially_delivered | invoiced | voided
  final String status;
  final String search;

  /// Supervise flow on: the supervision pills apply.
  final bool supFlow;

  /// all | yes | no
  final String sup;

  /// Search and supervision, everything except the status pill.
  bool passesBase(Map<String, dynamic> o) {
    final hay = '${o['voucher_number'] ?? ''} ${o['sales_orders']?['voucher_number'] ?? ''} ${o['customers']?['shop_name'] ?? ''}';
    if (!matchesQuery(hay, search)) return false;
    if (supFlow && sup != 'all') {
      final supervised = o['supervised_at'] != null;
      if (sup == 'yes' && !supervised) return false;
      if (sup == 'no' && (supervised || o['is_voided'] == true)) return false;
    }
    return true;
  }

  /// Voided with a reason that no admin has looked at yet (voids made before this existed carry no reason and are not flagged).
  static bool needsReview(Map<String, dynamic> o) =>
      o['is_voided'] == true && o['void_reason'] != null && o['void_reviewed_at'] == null;

  /// A voided DO keeps its old status (usually 'saved') and is marked is_voided, so it is told apart here.
  static bool isVoided(Map<String, dynamic> o) => o['is_voided'] == true || o['status'] == 'cancelled';

  /// A DO that was created but not processed yet: status 'saved' and still unlocked (processing locks it).
  static bool isDraft(Map<String, dynamic> o) =>
      !isVoided(o) && (o['status'] ?? 'saved') == 'saved' && o['is_locked'] != true;

  /// The words shown on the DO's status chip.
  static String label(Map<String, dynamic> o) {
    if (isVoided(o)) return 'Voided';
    if (isDraft(o)) return 'Draft';
    switch (o['status'] as String? ?? 'saved') {
      case 'saved': return 'Invoice pending';
      case 'partially_delivered': return 'Partial';
      case 'invoiced': return 'Sent for Invoice';
      default: return '${o['status']}';
    }
  }

  static bool _inPill(Map<String, dynamic> o, String pill) {
    if (pill == 'all') return true;
    if (pill == 'voided') return isVoided(o);
    if (pill == 'draft') return isDraft(o);
    if (pill == 'review') return needsReview(o);
    if (pill == 'saved') return !isVoided(o) && !isDraft(o) && (o['status'] ?? 'saved') == 'saved';
    return !isVoided(o) && o['status'] == pill; // voided DOs no longer count under Partial / Invoiced
  }

  bool matches(Map<String, dynamic> o) => passesBase(o) && _inPill(o, status);

  List<Map<String, dynamic>> apply(List<Map<String, dynamic>> rows) => rows.where(matches).toList();

  /// How many rows the list would show if the status pill [value] were chosen.
  int countFor(List<Map<String, dynamic>> rows, String value) =>
      rows.where((o) => passesBase(o) && _inPill(o, value)).length;
}
