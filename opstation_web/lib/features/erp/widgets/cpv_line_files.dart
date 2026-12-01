// ignore_for_file: avoid_web_libraries_in_flutter
import 'dart:async';
import 'dart:html' as html;
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/storage/image_compress.dart';
import '../../../core/theme/app_theme.dart';
import '../../../core/utils/unique_id.dart';
import 'proof_viewer.dart';

const String kCpvBucket = 'cpv-proofs';

/// A file already stored against a payment line.
class CpvSavedFile {
  final String id, path, name, mime;
  CpvSavedFile(this.id, this.path, this.name, this.mime);
  bool get isPdf => path.toLowerCase().endsWith('.pdf');
}

/// A file picked but not yet uploaded (it goes up, compressed, when the voucher is saved).
class CpvPendingFile {
  final String id = uniqueId('pf');
  final String name, mime;
  final Uint8List bytes;
  CpvPendingFile(this.name, this.mime, this.bytes);
  bool get isPdf => mime.contains('pdf') || name.toLowerCase().endsWith('.pdf');
}

/// Everything attached to one line.
class CpvLineFiles {
  final List<CpvSavedFile> saved = [];
  final List<CpvPendingFile> pending = [];
  final List<CpvSavedFile> removed = []; // saved files to delete at the next save
  int get count => saved.length + pending.length;
}

/// Compresses (photos) and uploads one pending file. Returns the stored row values.
Future<Map<String, dynamic>> uploadCpvFile(SupabaseClient c, {required String orgId, required String voucherId, required String attKey, required CpvPendingFile f, String? userId}) async {
  var bytes = f.bytes, mime = f.mime, name = f.name;
  if (mime.startsWith('image/')) {
    final (b, m, ext) = await compressImageBytes(bytes, mime: mime);
    bytes = b; mime = m;
    name = '${name.contains('.') ? name.substring(0, name.lastIndexOf('.')) : name}.$ext';
  }
  final safe = name.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
  final path = '$orgId/$voucherId/$attKey/${DateTime.now().millisecondsSinceEpoch}_$safe';
  await c.storage.from(kCpvBucket).uploadBinary(path, bytes, fileOptions: FileOptions(contentType: mime.isEmpty ? null : mime, upsert: true));
  return {
    'id': uniqueId('cpvf'), 'org_id': orgId, 'voucher_id': voucherId, 'att_key': attKey,
    'path': path, 'file_name': name, 'mime': mime, 'size_bytes': bytes.length, 'created_by': userId,
  };
}

/// First click on an empty line: straight to the file picker (no popup). Returns when files are read.
Future<void> pickCpvFilesDirect(BuildContext context, CpvLineFiles files) {
  final done = Completer<void>();
  final input = html.FileUploadInputElement()..accept = 'image/*,application/pdf'..multiple = true;
  input.onChange.listen((_) async {
    final msgs = <String>[];
    for (final f in (input.files ?? <html.File>[])) {
      final isImg = f.type.startsWith('image/');
      if (!isImg && f.size > 5 * 1024 * 1024) { msgs.add('${f.name} is a PDF over 5 MB'); continue; }
      if (isImg && f.size > 25 * 1024 * 1024) { msgs.add('${f.name} is over 25 MB'); continue; }
      final rd = html.FileReader()..readAsArrayBuffer(f);
      await rd.onLoadEnd.first;
      final r = rd.result;
      if (r is! ByteBuffer && r is! Uint8List) continue;
      files.pending.add(CpvPendingFile(f.name, f.type, r is Uint8List ? r : (r as ByteBuffer).asUint8List()));
    }
    if (msgs.isNotEmpty && context.mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Skipped: ${msgs.join(', ')}. Choose smaller files.')));
    if (!done.isCompleted) done.complete();
  });
  input.addEventListener('cancel', (_) { if (!done.isCompleted) done.complete(); });
  input.click();
  return done.future;
}

/// Popup listing a line's files: add several, view in a popup, remove (until the voucher is posted).
Future<void> showCpvLineFiles(BuildContext context, {required CpvLineFiles files, required String title, required bool locked}) {
  return showDialog<void>(context: context, builder: (ctx) => _FilesDialog(files: files, title: title, locked: locked));
}

class _FilesDialog extends StatefulWidget {
  final CpvLineFiles files; final String title; final bool locked;
  const _FilesDialog({required this.files, required this.title, required this.locked});
  @override State<_FilesDialog> createState() => _FilesDialogState();
}

class _FilesDialogState extends State<_FilesDialog> {
  String? _err;

  void _add() {
    final input = html.FileUploadInputElement()..accept = 'image/*,application/pdf'..multiple = true;
    input.onChange.listen((_) {
      for (final f in (input.files ?? <html.File>[])) {
        final isImg = f.type.startsWith('image/');
        if (!isImg && f.size > 5 * 1024 * 1024) { setState(() => _err = '${f.name} is a PDF over 5 MB. Choose a smaller one.'); continue; }
        if (isImg && f.size > 25 * 1024 * 1024) { setState(() => _err = '${f.name} is over 25 MB. Choose a smaller one.'); continue; }
        final rd = html.FileReader()..readAsArrayBuffer(f);
        rd.onLoadEnd.listen((_) {
          final r = rd.result;
          if (r is! ByteBuffer && r is! Uint8List) return;
          final bytes = r is Uint8List ? r : (r as ByteBuffer).asUint8List();
          if (!mounted) return;
          setState(() { widget.files.pending.add(CpvPendingFile(f.name, f.type, bytes)); _err = null; });
        });
      }
    });
    input.click();
  }

  void _viewPending(CpvPendingFile p) {
    if (p.isPdf) return;
    showDialog<void>(context: context, builder: (ctx) => Dialog(
      clipBehavior: Clip.antiAlias,
      child: Stack(children: [
        InteractiveViewer(child: Image.memory(p.bytes, fit: BoxFit.contain)),
        Positioned(top: 4, right: 4, child: IconButton(icon: const Icon(Icons.close), onPressed: () => Navigator.of(ctx).pop())),
      ]),
    ));
  }

  @override Widget build(BuildContext context) {
    final f = widget.files;
    Widget row(IconData ic, String name, String sub, VoidCallback? onView, VoidCallback? onRemove) => Container(
      margin: const EdgeInsets.only(bottom: 6),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(border: Border.all(color: AppTheme.border), borderRadius: BorderRadius.circular(6)),
      child: Row(children: [
        Icon(ic, size: 18, color: AppTheme.primary), const SizedBox(width: 8),
        Expanded(child: InkWell(onTap: onView, child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(name, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600)),
          if (sub.isNotEmpty) Text(sub, style: const TextStyle(fontSize: 10.5, color: AppTheme.textSecondary)),
        ]))),
        if (onView != null) TextButton(onPressed: onView, child: const Text('View')),
        if (onRemove != null) IconButton(icon: Icon(Icons.close, size: 16, color: Colors.red.shade300), onPressed: onRemove, tooltip: 'Remove'),
      ]),
    );
    return AlertDialog(
      title: Text(widget.title, style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w800)),
      content: SizedBox(width: 460, child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
        if (f.count == 0) const Padding(padding: EdgeInsets.symmetric(vertical: 14), child: Text('No files attached to this line.', style: TextStyle(color: AppTheme.textSecondary))),
        Flexible(child: SingleChildScrollView(child: Column(children: [
          for (final s in f.saved) row(s.isPdf ? Icons.picture_as_pdf_outlined : Icons.image_outlined, s.name, '', () => showProofViewer(context, s.path, bucket: kCpvBucket),
              widget.locked ? null : () => setState(() { f.saved.remove(s); f.removed.add(s); })),
          for (final p in f.pending) row(p.isPdf ? Icons.picture_as_pdf_outlined : Icons.image_outlined, p.name, 'Uploads when you save', p.isPdf ? null : () => _viewPending(p),
              () => setState(() => f.pending.remove(p))),
        ]))),
        if (_err != null) Padding(padding: const EdgeInsets.only(top: 6), child: Text(_err!, style: TextStyle(color: Colors.red.shade700, fontSize: 12))),
        if (!widget.locked) Padding(padding: const EdgeInsets.only(top: 8), child: OutlinedButton.icon(icon: const Icon(Icons.attach_file, size: 16), label: const Text('Add files or photos'), onPressed: _add)),
        if (!widget.locked) const Padding(padding: EdgeInsets.only(top: 6), child: Text('Photos are shrunk automatically when you save. PDFs up to 5 MB.', style: TextStyle(fontSize: 10.5, color: AppTheme.textSecondary))),
      ])),
      actions: [TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Done'))],
    );
  }
}
