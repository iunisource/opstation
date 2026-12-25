import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../../core/storage/photo_url.dart';
import '../../../core/theme/app_colors.dart';
import 'driver_colors.dart';
import 'driver_i18n.dart';

/// An icon with a small round badge in its corner.
class BadgedIcon extends StatelessWidget {
  final IconData icon;
  final IconData? badge;
  final double size;
  final Color? color; // null: the screen's text colour (follows light / dark)
  final Color? badgeBg;
  final Color badgeFg;
  const BadgedIcon({
    super.key,
    required this.icon,
    this.badge,
    this.size = 28,
    this.color,
    this.badgeBg,
    this.badgeFg = Colors.white,
  });

  @override
  Widget build(BuildContext context) {
    DC.sync(context);
    final bd = size * 0.52;
    return SizedBox(
      width: size * 1.22,
      height: size * 1.12,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          PositionedDirectional(
              start: 0,
              top: 0,
              child: Icon(icon, size: size, color: color ?? DC.ink)),
          if (badge != null)
            PositionedDirectional(
              end: 0,
              bottom: 0,
              child: Container(
                width: bd,
                height: bd,
                decoration: BoxDecoration(
                    color: badgeBg ?? DC.ink, shape: BoxShape.circle),
                child: Icon(badge, size: bd * 0.7, color: badgeFg),
              ),
            ),
        ],
      ),
    );
  }
}

/// What happened to the goods: check = delivered, arrow_upward = picked up, close = not done.
enum GoodsBadge { delivered, pickup, notDone }

/// Goods are always the inventory_2 box with a small round badge: the same box everywhere.
class GoodsIcon extends StatelessWidget {
  final GoodsBadge badge;
  final double size;
  final Color? color; // null: the screen's text colour (follows light / dark)

  /// On a coloured background the badge is white with a coloured mark.
  final bool onDark;
  const GoodsIcon(
      {super.key,
      required this.badge,
      this.size = 28,
      this.color,
      this.onDark = false});

  @override
  Widget build(BuildContext context) {
    DC.sync(context);
    final (icon, bg) = switch (badge) {
      GoodsBadge.delivered => (Icons.check, DC.green),
      GoodsBadge.pickup => (Icons.arrow_upward, DC.purple),
      GoodsBadge.notDone => (Icons.close, DC.red),
    };
    return BadgedIcon(
      icon: Icons.inventory_2,
      badge: icon,
      size: size,
      color: color,
      badgeBg: onDark ? Colors.white : bg,
      badgeFg: onDark ? bg : Colors.white,
    );
  }
}

/// The photo part of the delivered / not-done screens: a large black camera button, thumbnails
/// with a delete button, at most 3.
class PodPhotoBlock extends StatelessWidget {
  final List<String> paths;
  final VoidCallback onAdd;
  final ValueChanged<int> onRemove;
  const PodPhotoBlock(
      {super.key,
      required this.paths,
      required this.onAdd,
      required this.onRemove});

  static const maxPhotos = 3;

  @override
  Widget build(BuildContext context) {
    DC.sync(context);
    final full = paths.length >= maxPhotos;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (!full)
          SizedBox(
            height: 62,
            child: ElevatedButton(
              onPressed: onAdd,
              style: ElevatedButton.styleFrom(
                backgroundColor: DC.black,
                foregroundColor: Colors.white,
                shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(16)),
                padding: const EdgeInsets.symmetric(horizontal: 16),
              ),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  const Icon(Icons.photo_camera, size: 28, color: Colors.white),
                  const SizedBox(width: 14),
                  Flexible(
                      child: Bi.w(paths.isEmpty ? 'takephoto' : 'onemore',
                          color: Colors.white, urSize: 22, enSize: 13)),
                ],
              ),
            ),
          ),
        if (paths.isNotEmpty) ...[
          const SizedBox(height: 12),
          Wrap(
            spacing: 12,
            runSpacing: 12,
            children: [
              for (int i = 0; i < paths.length; i++)
                SizedBox(
                  width: 96,
                  height: 96,
                  child: Stack(
                    clipBehavior: Clip.none,
                    children: [
                      Positioned.fill(
                        child: ClipRRect(
                          borderRadius: BorderRadius.circular(12),
                          child: Image.file(File(paths[i]),
                              fit: BoxFit.cover,
                              errorBuilder: (_, __, ___) => Container(
                                  color: DC.grey,
                                  child: const Icon(Icons.broken_image))),
                        ),
                      ),
                      PositionedDirectional(
                        top: -12,
                        end: -12,
                        child: InkResponse(
                          onTap: () => onRemove(i),
                          radius: 28,
                          child: Container(
                            width: 48,
                            height: 48,
                            alignment: Alignment.center,
                            child: Container(
                              width: 32,
                              height: 32,
                              decoration: BoxDecoration(
                                  color: DC.black, shape: BoxShape.circle),
                              child: const Icon(Icons.close,
                                  size: 20, color: Colors.white),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
            ],
          ),
        ],
      ],
    );
  }
}

/// Compact coordinates chip for settled stops. Shows lat/lng truncated
/// to 5 decimal places (~1m precision — more than enough for PoD).
///
/// Tap  → copies "lat, lng" to clipboard + shows a brief snackbar.
/// Long-press → opens Google Maps at the captured location.
class CoordsButton extends StatelessWidget {
  final double lat;
  final double lng;
  const CoordsButton({required this.lat, required this.lng});

  String get _formatted =>
      '${lat.toStringAsFixed(5)}, ${lng.toStringAsFixed(5)}';

  Future<void> _copy(BuildContext context) async {
    await Clipboard.setData(ClipboardData(text: _formatted));
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Coordinates copied to clipboard'),
          duration: Duration(seconds: 2),
        ),
      );
    }
  }

  Future<void> _openMaps(BuildContext context) async {
    final uri = Uri.parse(
      'https://www.google.com/maps/search/?api=1&query=$lat,$lng',
    );
    try {
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    } catch (_) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Could not open maps.')),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    DC.sync(context);
    return GestureDetector(
      onTap: () => _copy(context),
      onLongPress: () => _openMaps(context),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
        decoration: BoxDecoration(
          color: AppColors.primaryLight,
          borderRadius: BorderRadius.circular(4),
          border: Border.all(
            color: AppColors.primary.withOpacity(0.25),
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(
              Icons.my_location,
              size: 9,
              color: AppColors.primary,
            ),
            const SizedBox(width: 3),
            Text(
              _formatted,
              style: const TextStyle(
                fontSize: 9,
                fontWeight: FontWeight.w600,
                color: AppColors.primary,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Read-only photo thumbnail strip for settled stops.
/// Tap any thumbnail to open a full-screen viewer.
class SettledPhotoStrip extends StatelessWidget {
  final List<String> paths;
  const SettledPhotoStrip({required this.paths});

  static const _size = 64.0;

  @override
  Widget build(BuildContext context) {
    DC.sync(context);
    return SizedBox(
      height: _size,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        itemCount: paths.length,
        separatorBuilder: (_, __) => const SizedBox(width: 6),
        itemBuilder: (_, i) {
          return GestureDetector(
            onTap: () => _viewFull(context, i),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(8),
              child: PhotoUrl.isRemote(paths[i])
                  ? Image.network(
                      PhotoUrl.build(paths[i]),
                      width: _size,
                      height: _size,
                      fit: BoxFit.cover,
                      errorBuilder: (_, __, ___) => Container(
                        width: _size,
                        height: _size,
                        color: AppColors.borderLight,
                        alignment: Alignment.center,
                        child: const Icon(Icons.broken_image_outlined,
                            size: 20, color: AppColors.textTertiaryLight),
                      ),
                    )
                  : Image.file(
                      File(paths[i]),
                      width: _size,
                      height: _size,
                      fit: BoxFit.cover,
                      errorBuilder: (_, __, ___) => Container(
                        width: _size,
                        height: _size,
                        color: AppColors.borderLight,
                        alignment: Alignment.center,
                        child: const Icon(Icons.broken_image_outlined,
                            size: 20, color: AppColors.textTertiaryLight),
                      ),
                    ),
            ),
          );
        },
      ),
    );
  }

  void _viewFull(BuildContext context, int initialIndex) {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        fullscreenDialog: true,
        builder: (_) => PhotoViewer(
          paths: paths,
          initialIndex: initialIndex,
        ),
      ),
    );
  }
}

/// Full-screen swipeable photo viewer. Shown when the driver or admin
/// taps a thumbnail on a settled stop.
class PhotoViewer extends StatefulWidget {
  final List<String> paths;
  final int initialIndex;
  const PhotoViewer({required this.paths, required this.initialIndex});

  @override
  State<PhotoViewer> createState() => _PhotoViewerState();
}

class _PhotoViewerState extends State<PhotoViewer> {
  late final PageController _ctrl;
  late int _current;

  @override
  void initState() {
    super.initState();
    _current = widget.initialIndex;
    _ctrl = PageController(initialPage: widget.initialIndex);
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    DC.sync(context);
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        title: Text(
          '${_current + 1} / ${widget.paths.length}',
          style: const TextStyle(color: Colors.white, fontSize: 16),
        ),
        leading: IconButton(
          icon: const Icon(Icons.close, color: Colors.white),
          onPressed: () => Navigator.of(context).pop(),
        ),
      ),
      body: PageView.builder(
        controller: _ctrl,
        onPageChanged: (i) => setState(() => _current = i),
        itemCount: widget.paths.length,
        itemBuilder: (_, i) => InteractiveViewer(
          child: Center(
            child: PhotoUrl.isRemote(widget.paths[i])
                ? Image.network(
                    PhotoUrl.build(widget.paths[i]),
                    fit: BoxFit.contain,
                    errorBuilder: (_, __, ___) => const Center(
                      child: Icon(Icons.broken_image_outlined,
                          size: 48, color: Colors.white54),
                    ),
                  )
                : Image.file(
                    File(widget.paths[i]),
                    fit: BoxFit.contain,
                    errorBuilder: (_, __, ___) => const Center(
                      child: Icon(Icons.broken_image_outlined,
                          size: 48, color: Colors.white54),
                    ),
                  ),
          ),
        ),
      ),
    );
  }
}
