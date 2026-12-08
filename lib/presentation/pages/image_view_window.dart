import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:window_manager/window_manager.dart';

import '../widgets/app_text_shortcuts.dart';
import '../../core/theme/app_colors.dart';
import '../../injection_container.dart';
import '../blocs/theme/theme_cubit.dart';
import '../blocs/theme/theme_state.dart';

/// Standalone, freely resizable window that shows a single image the user
/// double-clicked in a reading pane. The [src] is an `http(s)` URL, a `file:`
/// URL, or an inline `data:` URL — inline `cid:` images are resolved before
/// the HTML is rendered, to a file in [InlineAttachmentCache] on desktop and
/// to a data URL on mobile.
class ImageViewWindowApp extends StatelessWidget {
  const ImageViewWindowApp({super.key, required this.arguments});

  final Map<String, dynamic> arguments;

  static final _darkTheme = ThemeData(
    colorScheme: ColorScheme.fromSeed(
      seedColor: const Color(0xFF7C83FD),
      brightness: Brightness.dark,
    ),
    useMaterial3: true,
  );

  static final _lightTheme = ThemeData(
    colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xFF7C83FD)),
    useMaterial3: true,
  );

  @override
  Widget build(BuildContext context) {
    return BlocProvider<ThemeCubit>(
      create: (_) => sl<ThemeCubit>()..load(),
      child: BlocBuilder<ThemeCubit, ThemeState>(
        builder: (context, themeState) {
          return MaterialApp(
            shortcuts: appShortcuts,
            debugShowCheckedModeBanner: false,
            theme: _lightTheme,
            darkTheme: _darkTheme,
            themeMode: switch (themeState.mode) {
              AppThemeMode.light => ThemeMode.light,
              AppThemeMode.dark => ThemeMode.dark,
              AppThemeMode.system => ThemeMode.system,
            },
            home: ImageViewPage(
              src: arguments['src'] as String? ?? '',
              onClose: () => windowManager.close(),
            ),
          );
        },
      ),
    );
  }
}

/// The image, zoomable, under a title bar with a close button: the whole of
/// [ImageViewWindowApp]'s window on desktop, and a dialog's content on the web,
/// where there are no windows to open.
class ImageViewPage extends StatelessWidget {
  const ImageViewPage({super.key, required this.src, required this.onClose});

  final String src;
  final VoidCallback onClose;

  Widget _buildImage(AppColors c) {
    if (src.isEmpty) return _ImageError(colors: c);

    Widget errorBuilder(BuildContext _, Object _, StackTrace? _) =>
        _ImageError(colors: c);

    if (src.startsWith('data:')) {
      final data = Uri.tryParse(src)?.data;
      if (data == null) return _ImageError(colors: c);
      return Image.memory(
        data.contentAsBytes(),
        fit: BoxFit.contain,
        errorBuilder: errorBuilder,
      );
    }

    if (src.startsWith('file:')) {
      final uri = Uri.tryParse(src);
      if (uri == null) return _ImageError(colors: c);
      return Image.file(
        File(uri.toFilePath()),
        fit: BoxFit.contain,
        errorBuilder: errorBuilder,
      );
    }

    return Image.network(
      src,
      fit: BoxFit.contain,
      // On the web Flutter fetches the bytes itself, which another site's
      // image allows only with CORS; fall back to an <img> element, as the
      // message body itself shows it. Ignored elsewhere.
      webHtmlElementStrategy: WebHtmlElementStrategy.fallback,
      errorBuilder: errorBuilder,
      loadingBuilder: (context, child, progress) {
        if (progress == null) return child;
        return const Center(
          child: CircularProgressIndicator(strokeWidth: 2),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Scaffold(
      backgroundColor: c.surfacePanel,
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _TitleBar(onClose: onClose),
          Divider(height: 1, color: c.border),
          Expanded(
            child: Container(
              color: c.surfaceBase,
              padding: const EdgeInsets.all(16),
              child: InteractiveViewer(
                minScale: 0.2,
                maxScale: 8.0,
                child: Center(child: _buildImage(c)),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _ImageError extends StatelessWidget {
  const _ImageError({required this.colors});

  final AppColors colors;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.broken_image_outlined, size: 40, color: colors.textMuted),
          const SizedBox(height: 8),
          Text(
            'Unable to display image',
            style: TextStyle(color: colors.textMuted, fontSize: 13),
          ),
        ],
      ),
    );
  }
}

class _TitleBar extends StatelessWidget {
  const _TitleBar({required this.onClose});

  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Container(
      height: 44,
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Row(
        children: [
          Icon(Icons.image_outlined, size: 16, color: c.textMuted),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              'Image',
              style: TextStyle(
                fontSize: 14,
                fontWeight: FontWeight.w600,
                color: c.textPrimary,
              ),
              overflow: TextOverflow.ellipsis,
            ),
          ),
          IconButton(
            icon: const Icon(Icons.close, size: 18),
            onPressed: onClose,
            color: c.textMuted,
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
          ),
        ],
      ),
    );
  }
}
