import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../../../core/theme/app_theme.dart';

/// Remark templates of an organisation (app_config 'org.remark_templates', a JSON list of texts).
class RemarkTemplates {
  static const key = 'org.remark_templates';

  /// Org-wide row only (branch_id NULL or empty, depending on how it was first saved).
  static Future<List<String>> load(String orgId) async {
    try {
      final rows = await Supabase.instance.client.from('app_config').select('value, branch_id')
          .eq('org_id', orgId).eq('key', key);
      for (final r in rows as List) {
        if (r['branch_id'] == null || '${r['branch_id']}'.isEmpty) {
          final v = jsonDecode('${r['value'] ?? '[]'}');
          if (v is List) return [for (final e in v) if ('$e'.trim().isNotEmpty) '$e'.trim()];
        }
      }
    } catch (_) {}
    return [];
  }

  /// Any user of the organisation may save templates (they are shared by every screen user):
  /// the database function checks org membership. Falls back to a direct write (admins) when the
  /// function is not installed yet.
  static Future<void> save(String orgId, List<String> list) async {
    final db = Supabase.instance.client;
    try {
      await db.rpc('save_remark_templates', params: {'p_org_id': orgId, 'p_value': jsonEncode(list)});
    } on PostgrestException catch (e) {
      if (e.code != 'PGRST202' && e.code != '42883') rethrow; // function missing -> old path
      await db.from('app_config').upsert(
          {'key': key, 'value': jsonEncode(list), 'org_id': orgId}, onConflict: 'key,org_id,branch_id');
    }
  }
}

/// A Remarks box that saves itself while you type (no Save button) and can insert a remark
/// template. [onSave] gets the trimmed text, or null when the box is empty.
class RemarksField extends StatefulWidget {
  final String orgId;
  final String initial;
  final bool enabled;
  final Future<void> Function(String? text) onSave;
  final String hint;
  final ValueChanged<String>? onChanged; // every keystroke, for callers that read the text elsewhere
  const RemarksField({super.key, required this.orgId, required this.initial, required this.onSave, this.enabled = true, this.hint = 'Remarks', this.onChanged});
  @override
  State<RemarksField> createState() => _RemarksFieldState();
}

class _RemarksFieldState extends State<RemarksField> {
  late final TextEditingController _ctrl = TextEditingController(text: widget.initial);
  Timer? _debounce;
  String _saved = '';
  String _state = ''; // '', 'saving', 'saved', 'error'
  List<String> _templates = [];

  @override
  void initState() {
    super.initState();
    _saved = widget.initial.trim();
    RemarkTemplates.load(widget.orgId).then((t) { if (mounted) setState(() => _templates = t); });
  }

  @override
  void dispose() {
    _debounce?.cancel();
    // Anything typed in the last moments is still saved.
    if (_ctrl.text.trim() != _saved) {
      final t = _ctrl.text.trim();
      widget.onSave(t.isEmpty ? null : t);
    }
    _ctrl.dispose();
    super.dispose();
  }

  void _changed(String v) {
    widget.onChanged?.call(v);
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 700), _flush);
    if (_state != '') setState(() => _state = '');
  }

  Future<void> _flush() async {
    final t = _ctrl.text.trim();
    if (t == _saved) return;
    if (mounted) setState(() => _state = 'saving');
    try {
      await widget.onSave(t.isEmpty ? null : t);
      _saved = t;
      if (mounted) setState(() => _state = 'saved');
    } catch (_) {
      if (mounted) setState(() => _state = 'error');
    }
  }

  void _insert(String t) {
    final cur = _ctrl.text.trim();
    _ctrl.text = cur.isEmpty ? t : '$cur $t';
    _ctrl.selection = TextSelection.collapsed(offset: _ctrl.text.length);
    _changed(_ctrl.text);
    setState(() {});
  }

  Future<void> _saveAsTemplate() async {
    final t = _ctrl.text.trim();
    if (t.isEmpty || _templates.contains(t)) return;
    final next = [..._templates, t];
    try {
      await RemarkTemplates.save(widget.orgId, next);
      if (mounted) setState(() => _templates = next);
    } catch (_) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Could not save the template. Try again.')));
    }
  }

  @override
  Widget build(BuildContext context) {
    final status = switch (_state) {
      'saving' => const Text('Saving…', style: TextStyle(fontSize: 11, color: AppTheme.textSecondary)),
      'saved' => const Text('Saved', style: TextStyle(fontSize: 11, color: Colors.green)),
      'error' => const Text('Not saved, check connection', style: TextStyle(fontSize: 11, color: Colors.red)),
      _ => const SizedBox.shrink(),
    };
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      TextField(
        controller: _ctrl,
        enabled: widget.enabled,
        minLines: 1, maxLines: 3,
        onChanged: _changed,
        onEditingComplete: _flush,
        decoration: InputDecoration(
          hintText: widget.hint,
          isDense: true,
          border: const OutlineInputBorder(),
          suffixIcon: widget.enabled
              ? PopupMenuButton<String>(
                  tooltip: 'Remark templates',
                  icon: const Icon(Icons.bookmarks_outlined, size: 18),
                  onSelected: (v) {
                    if (v == '__save') { _saveAsTemplate(); } else { _insert(v); }
                  },
                  itemBuilder: (_) => [
                    if (_templates.isEmpty)
                      const PopupMenuItem<String>(enabled: false, child: Text('No templates yet')),
                    for (final t in _templates)
                      PopupMenuItem<String>(value: t, child: ConstrainedBox(constraints: const BoxConstraints(maxWidth: 360),
                          child: Text(t, maxLines: 2, overflow: TextOverflow.ellipsis))),
                    if (_ctrl.text.trim().isNotEmpty && !_templates.contains(_ctrl.text.trim())) ...[
                      const PopupMenuDivider(),
                      const PopupMenuItem<String>(value: '__save', child: Text('Save this remark as a template')),
                    ],
                  ],
                )
              : null,
        ),
        style: const TextStyle(fontSize: 13),
      ),
      Padding(padding: const EdgeInsets.only(top: 2, left: 2), child: SizedBox(height: 14, child: status)),
    ]);
  }
}
