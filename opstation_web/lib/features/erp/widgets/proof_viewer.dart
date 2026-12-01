// ignore_for_file: avoid_web_libraries_in_flutter
import 'dart:html' as html;

import 'package:flutter/material.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/theme/app_theme.dart';
import '../../../core/utils/friendly_error.dart';

/// Opens a collection attachment in a popup over the current screen (no new tab).
/// Photos can be zoomed and dragged; a PDF cannot be shown inline, so it offers a button.
Future<void> showProofViewer(BuildContext context, String path, {String bucket = 'collection-proofs'}) async {
  final String url;
  try {
    url = await Supabase.instance.client.storage.from(bucket).createSignedUrl(path, 900);
  } catch (e) {
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(friendlyError('Could not open the attachment', e))));
    }
    return;
  }
  if (!context.mounted) return;
  final isPdf = path.toLowerCase().endsWith('.pdf');
  final name = path.split('/').last;
  final size = MediaQuery.of(context).size;
  await showDialog<void>(
    context: context,
    builder: (ctx) => Dialog(
      insetPadding: const EdgeInsets.all(24),
      clipBehavior: Clip.antiAlias,
      child: SizedBox(
        width: size.width * 0.8,
        height: size.height * 0.85,
        child: Column(children: [
          Container(
            color: const Color(0xFFF8FAFC),
            padding: const EdgeInsets.fromLTRB(16, 6, 6, 6),
            child: Row(children: [
              const Icon(Icons.attach_file, size: 18, color: AppTheme.primary),
              const SizedBox(width: 8),
              Expanded(child: Text(name, overflow: TextOverflow.ellipsis, style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 13))),
              TextButton.icon(
                icon: const Icon(Icons.open_in_new, size: 16),
                label: const Text('Open in new tab'),
                onPressed: () => html.window.open(url, '_blank'),
              ),
              IconButton(icon: const Icon(Icons.close), onPressed: () => Navigator.of(ctx).pop()),
            ]),
          ),
          const Divider(height: 1),
          Expanded(
            child: isPdf
                ? Center(
                    child: Column(mainAxisSize: MainAxisSize.min, children: [
                      const Icon(Icons.picture_as_pdf_outlined, size: 56, color: AppTheme.textSecondary),
                      const SizedBox(height: 10),
                      const Text('A PDF cannot be previewed here.', style: TextStyle(color: AppTheme.textSecondary)),
                      const SizedBox(height: 10),
                      ElevatedButton.icon(
                        icon: const Icon(Icons.open_in_new, size: 16),
                        label: const Text('Open PDF'),
                        onPressed: () => html.window.open(url, '_blank'),
                      ),
                    ]),
                  )
                : Container(
                    color: Colors.black,
                    child: InteractiveViewer(
                      minScale: 0.5,
                      maxScale: 6,
                      child: Center(
                        child: Image.network(
                          url,
                          fit: BoxFit.contain,
                          loadingBuilder: (c, child, p) => p == null ? child : const Center(child: CircularProgressIndicator()),
                          errorBuilder: (c, e, s) => const Center(child: Text('Could not load the picture.', style: TextStyle(color: Colors.white70))),
                        ),
                      ),
                    ),
                  ),
          ),
        ]),
      ),
    ),
  );
}
