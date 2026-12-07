import 'package:flutter/material.dart';

import 'models.dart';

/// Renders one in-app message in its layout. Lives above the app's
/// Navigator (MaterialApp `builder`), so it uses nothing that needs an
/// Overlay (no tooltips) and brings its own [Material].
class InAppMessageView extends StatelessWidget {
  const InAppMessageView({
    super.key,
    required this.message,
    required this.onButton,
    required this.onDismiss,
  });

  final PusheeInAppMessage message;
  final void Function(PusheeInAppButton button) onButton;
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) {
    final content = message.content;
    final dark =
        MediaQuery.maybePlatformBrightnessOf(context) == Brightness.dark;
    final colors = content.colorsFor(dark: dark);
    final body = _MessageBody(
      content: content,
      colors: colors,
      onButton: onButton,
      onClose: onDismiss,
      compact: content.layout.isBanner,
    );

    final Widget child;
    switch (content.layout) {
      case PusheeInAppLayout.modal:
        child = _Barrier(
          color: colors.overlay,
          onTap: onDismiss,
          child: Center(
            child: SafeArea(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 400),
                  child: _Panel(colors: colors, child: body),
                ),
              ),
            ),
          ),
        );
      case PusheeInAppLayout.card:
        child = _Barrier(
          color: colors.overlay,
          onTap: onDismiss,
          child: Align(
            alignment: Alignment.bottomCenter,
            child: SafeArea(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 480),
                  child: _Panel(colors: colors, child: body),
                ),
              ),
            ),
          ),
        );
      case PusheeInAppLayout.fullscreen:
        child = ColoredBox(
          color: colors.background,
          child: SafeArea(
            child: Center(
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(24),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 560),
                  child: body,
                ),
              ),
            ),
          ),
        );
      case PusheeInAppLayout.bannerTop:
      case PusheeInAppLayout.bannerBottom:
        final top = content.layout == PusheeInAppLayout.bannerTop;
        // Only the banner itself takes touches; the app stays usable.
        child = Align(
          alignment: top ? Alignment.topCenter : Alignment.bottomCenter,
          child: SafeArea(
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 560),
                child: Dismissible(
                  key: ValueKey('pushee-iam-${message.id}'),
                  direction: top ? DismissDirection.up : DismissDirection.down,
                  onDismissed: (_) => onDismiss(),
                  child: _Panel(colors: colors, child: body),
                ),
              ),
            ),
          ),
        );
    }
    return Material(type: MaterialType.transparency, child: child);
  }
}

class _Barrier extends StatelessWidget {
  const _Barrier({
    required this.color,
    required this.onTap,
    required this.child,
  });

  final Color color;
  final VoidCallback onTap;
  final Widget child;

  @override
  Widget build(BuildContext context) => Stack(
    fit: StackFit.expand,
    children: [
      GestureDetector(
        key: const ValueKey('pushee-iam-barrier'),
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: ColoredBox(color: color),
      ),
      child,
    ],
  );
}

class _Panel extends StatelessWidget {
  const _Panel({required this.colors, required this.child});

  final PusheeInAppColors colors;
  final Widget child;

  @override
  Widget build(BuildContext context) => DecoratedBox(
    decoration: BoxDecoration(
      color: colors.background,
      borderRadius: BorderRadius.circular(16),
      boxShadow: const [
        BoxShadow(
          color: Color(0x33000000),
          blurRadius: 24,
          offset: Offset(0, 8),
        ),
      ],
    ),
    child: ClipRRect(
      borderRadius: BorderRadius.circular(16),
      // Absorbs taps so they do not reach the barrier behind the panel.
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () {},
        child: Padding(padding: const EdgeInsets.all(20), child: child),
      ),
    ),
  );
}

class _MessageBody extends StatelessWidget {
  const _MessageBody({
    required this.content,
    required this.colors,
    required this.onButton,
    required this.onClose,
    required this.compact,
  });

  final PusheeInAppContent content;
  final PusheeInAppColors colors;
  final void Function(PusheeInAppButton button) onButton;
  final VoidCallback onClose;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    final title = content.title;
    final body = content.body;
    final image = content.imageUrl;
    final buttons = content.buttons;

    final column = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: compact
          ? CrossAxisAlignment.start
          : CrossAxisAlignment.center,
      children: [
        if (image != null) ...[
          ClipRRect(
            borderRadius: BorderRadius.circular(compact ? 8 : 12),
            child: ConstrainedBox(
              constraints: BoxConstraints(maxHeight: compact ? 64 : 220),
              child: Image.network(
                image.toString(),
                fit: BoxFit.cover,
                errorBuilder: (_, _, _) => const SizedBox.shrink(),
              ),
            ),
          ),
          const SizedBox(height: 12),
        ],
        if (title != null)
          Text(
            title,
            textAlign: compact ? TextAlign.start : TextAlign.center,
            style: (compact ? textTheme.titleMedium : textTheme.titleLarge)
                ?.copyWith(color: colors.text, fontWeight: FontWeight.w600),
          ),
        if (title != null && body != null) const SizedBox(height: 6),
        if (body != null)
          Text(
            body,
            textAlign: compact ? TextAlign.start : TextAlign.center,
            style: textTheme.bodyMedium?.copyWith(color: colors.text),
          ),
        if (buttons.isNotEmpty) ...[
          SizedBox(height: compact ? 12 : 20),
          _Buttons(
            buttons: buttons,
            colors: colors,
            onButton: onButton,
            row: compact,
          ),
        ],
      ],
    );

    if (!content.closeButton) return column;
    return Stack(
      children: [
        Padding(padding: const EdgeInsets.only(right: 28), child: column),
        Positioned(
          top: 0,
          right: 0,
          child: Semantics(
            button: true,
            label: 'Close',
            child: InkResponse(
              key: const ValueKey('pushee-iam-close'),
              onTap: onClose,
              radius: 20,
              child: Padding(
                padding: const EdgeInsets.all(6),
                child: Text(
                  '✕',
                  style: TextStyle(color: colors.text, fontSize: 18, height: 1),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _Buttons extends StatelessWidget {
  const _Buttons({
    required this.buttons,
    required this.colors,
    required this.onButton,
    required this.row,
  });

  final List<PusheeInAppButton> buttons;
  final PusheeInAppColors colors;
  final void Function(PusheeInAppButton button) onButton;
  final bool row;

  Widget _button(PusheeInAppButton button) {
    final style = button.primary
        ? TextButton.styleFrom(
            backgroundColor: colors.buttonBackground,
            foregroundColor: colors.buttonText,
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(10),
            ),
          )
        : TextButton.styleFrom(
            foregroundColor: colors.text,
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(10),
              side: BorderSide(color: colors.buttonBackground),
            ),
          );
    return TextButton(
      key: ValueKey('pushee-iam-button-${button.id}'),
      style: style,
      onPressed: () => onButton(button),
      child: Text(button.label, textAlign: TextAlign.center),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (row) {
      return Wrap(
        spacing: 8,
        runSpacing: 8,
        children: [for (final b in buttons) _button(b)],
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final (i, b) in buttons.indexed) ...[
          if (i > 0) const SizedBox(height: 8),
          _button(b),
        ],
      ],
    );
  }
}
