import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';

import 'inbox.dart';
import 'pushee.dart';

/// The texts of [PusheeInbox]. Defaults are English; pass your own for other
/// languages.
@immutable
class PusheeInboxStrings {
  const PusheeInboxStrings({
    this.markAllRead = 'Mark all read',
    this.emptyTitle = 'No messages',
    this.emptyMessage = 'Messages you receive will show up here.',
    this.errorTitle = 'Could not load messages',
    this.errorMessage = 'Check your connection and try again.',
    this.retry = 'Try again',
    this.delete = 'Delete',
    this.markRead = 'Mark as read',
    this.markUnread = 'Mark as unread',
    this.unread = 'Unread',
    this.loading = 'Loading messages',
    this.justNow = 'now',
  });

  final String markAllRead;
  final String emptyTitle;
  final String emptyMessage;
  final String errorTitle;
  final String errorMessage;
  final String retry;
  final String delete;
  final String markRead;
  final String markUnread;
  final String unread;
  final String loading;

  /// The default time label of a message younger than a minute.
  final String justNow;
}

/// Builds one row. Call [onTap] to open the message (marks it read and calls
/// [PusheeInbox.onSelect]).
typedef PusheeInboxItemBuilder =
    Widget Function(
      BuildContext context,
      PusheeInboxMessage message,
      VoidCallback onTap,
    );

/// Formats the time label of a message.
typedef PusheeInboxTimeFormatter =
    String Function(BuildContext context, DateTime createdAt);

/// A drop-in Message Center list.
///
/// ```dart
/// Scaffold(
///   appBar: AppBar(title: const Text('Inbox')),
///   body: PusheeInbox(
///     onSelect: (message) {
///       final link = message.deepLink;
///       if (link != null) openDeepLink(link);
///     },
///   ),
/// )
/// ```
///
/// Unread dot, title, body, relative time and image per row; pull to
/// refresh; the next page loads when the end of the list comes into view; a
/// tap marks the message read and calls [onSelect] (the app decides where to
/// go, e.g. [PusheeInboxMessage.deepLink]); swipe to delete; a "Mark all
/// read" button above the list; loading, empty and error states. Colors come
/// from the [Theme], so light and dark mode follow the app. Opening a
/// message here does not report a push `opened` event.
class PusheeInbox extends StatefulWidget {
  const PusheeInbox({
    super.key,
    this.controller,
    this.onSelect,
    this.itemBuilder,
    this.strings = const PusheeInboxStrings(),
    this.showMarkAllRead = true,
    this.timeFormatter,
    this.unreadColor,
    this.padding,
    this.emptyBuilder,
    this.errorBuilder,
  });

  /// Defaults to `Pushee.inbox`.
  final PusheeInboxController? controller;

  /// Called on tap, after the message was marked read.
  final ValueChanged<PusheeInboxMessage>? onSelect;

  /// Draws a row instead of the default one.
  final PusheeInboxItemBuilder? itemBuilder;
  final PusheeInboxStrings strings;

  /// Shows the "Mark all read" bar above the list. Turn it off to put the
  /// action elsewhere (call [PusheeInboxController.markAllRead]).
  final bool showMarkAllRead;

  /// Defaults to `now`, `5m`, `3h`, `2d`, then the short date.
  final PusheeInboxTimeFormatter? timeFormatter;

  /// The unread dot. Defaults to the theme's primary color.
  final Color? unreadColor;

  /// Padding of the list.
  final EdgeInsetsGeometry? padding;

  /// Replaces the empty state.
  final WidgetBuilder? emptyBuilder;

  /// Replaces the error state (shown when the first page failed). Call
  /// [retry] to try again.
  final Widget Function(
    BuildContext context,
    PusheeInboxException error,
    VoidCallback retry,
  )?
  errorBuilder;

  /// The default time label.
  static String defaultTimeLabel(
    BuildContext context,
    DateTime createdAt, {
    DateTime? now,
    String justNow = 'now',
  }) {
    final age = (now ?? DateTime.now()).difference(createdAt);
    if (age.inMinutes < 1) return justNow;
    if (age.inHours < 1) return '${age.inMinutes}m';
    if (age.inDays < 1) return '${age.inHours}h';
    if (age.inDays < 7) return '${age.inDays}d';
    final local = createdAt.toLocal();
    final localizations = Localizations.of<MaterialLocalizations>(
      context,
      MaterialLocalizations,
    );
    if (localizations != null) return localizations.formatShortDate(local);
    String two(int v) => v.toString().padLeft(2, '0');
    return '${local.year}-${two(local.month)}-${two(local.day)}';
  }

  @override
  State<PusheeInbox> createState() => _PusheeInboxState();
}

class _PusheeInboxState extends State<PusheeInbox> {
  late PusheeInboxController _controller;

  @override
  void initState() {
    super.initState();
    _controller = widget.controller ?? Pushee.inbox;
    _loadIfNeeded();
  }

  @override
  void didUpdateWidget(PusheeInbox oldWidget) {
    super.didUpdateWidget(oldWidget);
    final next = widget.controller ?? Pushee.inbox;
    if (!identical(next, _controller)) {
      _controller = next;
      _loadIfNeeded();
    }
  }

  void _loadIfNeeded() {
    if (!_controller.hasLoaded && !_controller.isLoading) {
      unawaited(_controller.refresh());
    }
  }

  void _select(PusheeInboxMessage message) {
    if (!message.read) _quietly(_controller.markRead(message.id));
    widget.onSelect?.call(message);
  }

  void _toggleRead(PusheeInboxMessage message) => _quietly(
    message.read
        ? _controller.markUnread(message.id)
        : _controller.markRead(message.id),
  );

  void _delete(PusheeInboxMessage message) =>
      _quietly(_controller.delete(message.id));

  /// The controller restores its state when a call fails; nothing else to do.
  static void _quietly(Future<Object?> future) =>
      unawaited(future.then((_) {}, onError: (Object _) {}));

  @override
  Widget build(BuildContext context) {
    return Material(
      type: MaterialType.transparency,
      child: ListenableBuilder(
        listenable: _controller,
        builder: (context, _) => Column(
          children: [
            if (widget.showMarkAllRead) _markAllReadBar(context),
            Expanded(child: _body(context)),
          ],
        ),
      ),
    );
  }

  Widget _markAllReadBar(BuildContext context) {
    final enabled = _controller.unreadCount > 0;
    return Align(
      alignment: AlignmentDirectional.centerEnd,
      child: Padding(
        padding: const EdgeInsetsDirectional.only(end: 8),
        child: TextButton(
          onPressed: enabled ? () => _quietly(_controller.markAllRead()) : null,
          child: Text(widget.strings.markAllRead),
        ),
      ),
    );
  }

  Widget _body(BuildContext context) {
    final c = _controller;
    if (c.messages.isEmpty && !c.hasLoaded && c.error == null) {
      return Center(
        child: CircularProgressIndicator(
          semanticsLabel: widget.strings.loading,
        ),
      );
    }
    if (c.messages.isEmpty) {
      final error = c.error;
      final placeholder = error != null
          ? (widget.errorBuilder?.call(
                  context,
                  error,
                  () => _quietly(c.refresh()),
                ) ??
                _ErrorState(
                  strings: widget.strings,
                  onRetry: () => _quietly(c.refresh()),
                ))
          : (widget.emptyBuilder?.call(context) ??
                _EmptyState(strings: widget.strings));
      return RefreshIndicator(
        onRefresh: c.refresh,
        child: LayoutBuilder(
          builder: (context, constraints) => ListView(
            physics: const AlwaysScrollableScrollPhysics(),
            padding: widget.padding,
            children: [
              ConstrainedBox(
                constraints: BoxConstraints(minHeight: constraints.maxHeight),
                child: Center(child: placeholder),
              ),
            ],
          ),
        ),
      );
    }
    final messages = c.messages;
    return RefreshIndicator(
      onRefresh: c.refresh,
      child: ListView.separated(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: widget.padding,
        itemCount: messages.length + (c.hasMore ? 1 : 0),
        separatorBuilder: (context, index) => const Divider(height: 1),
        itemBuilder: (context, index) {
          if (index >= messages.length) {
            // The end came into view: load the next page.
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (mounted) unawaited(c.loadMore());
            });
            return const Padding(
              padding: EdgeInsets.all(16),
              child: Center(child: CircularProgressIndicator()),
            );
          }
          return _item(context, messages[index]);
        },
      ),
    );
  }

  Widget _item(BuildContext context, PusheeInboxMessage message) {
    final strings = widget.strings;
    final builder = widget.itemBuilder;
    final row = builder != null
        ? builder(context, message, () => _select(message))
        : _PusheeInboxTile(
            message: message,
            strings: strings,
            unreadColor: widget.unreadColor,
            timeLabel:
                (widget.timeFormatter ??
                (context, date) => PusheeInbox.defaultTimeLabel(
                  context,
                  date,
                  justNow: strings.justNow,
                ))(context, message.createdAt),
            onTap: () => _select(message),
          );
    final scheme = Theme.of(context).colorScheme;
    return Semantics(
      customSemanticsActions: {
        CustomSemanticsAction(
          label: message.read ? strings.markUnread : strings.markRead,
        ): () =>
            _toggleRead(message),
        CustomSemanticsAction(label: strings.delete): () => _delete(message),
      },
      child: Dismissible(
        key: ValueKey('pushee-inbox-${message.id}'),
        direction: DismissDirection.endToStart,
        onDismissed: (_) => _delete(message),
        background: Container(
          color: scheme.error,
          alignment: AlignmentDirectional.centerEnd,
          padding: const EdgeInsetsDirectional.only(end: 24),
          child: Icon(
            Icons.delete_outline,
            color: scheme.onError,
            semanticLabel: strings.delete,
          ),
        ),
        child: row,
      ),
    );
  }
}

class _PusheeInboxTile extends StatelessWidget {
  const _PusheeInboxTile({
    required this.message,
    required this.strings,
    required this.timeLabel,
    required this.onTap,
    this.unreadColor,
  });

  final PusheeInboxMessage message;
  final PusheeInboxStrings strings;
  final String timeLabel;
  final VoidCallback onTap;
  final Color? unreadColor;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final text = theme.textTheme;
    final body = message.body;
    final image = message.imageUrl;
    final label = [
      if (!message.read) strings.unread,
      message.title,
      if (body != null && body.isNotEmpty) body,
      timeLabel,
    ].join(', ');

    return Semantics(
      button: true,
      label: label,
      excludeSemantics: true,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.only(top: 6, right: 12),
                child: Container(
                  key: ValueKey('pushee-inbox-dot-${message.id}'),
                  width: 8,
                  height: 8,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: message.read
                        ? Colors.transparent
                        : (unreadColor ?? scheme.primary),
                  ),
                ),
              ),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Expanded(
                          child: Text(
                            message.title,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: text.titleSmall?.copyWith(
                              fontWeight: message.read
                                  ? FontWeight.w400
                                  : FontWeight.w600,
                              color: scheme.onSurface,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Text(
                          timeLabel,
                          style: text.bodySmall?.copyWith(
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                    if (body != null && body.isNotEmpty) ...[
                      const SizedBox(height: 4),
                      Text(
                        body,
                        maxLines: 3,
                        overflow: TextOverflow.ellipsis,
                        style: text.bodyMedium?.copyWith(
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              if (image != null) ...[
                const SizedBox(width: 12),
                ClipRRect(
                  borderRadius: BorderRadius.circular(8),
                  child: Image.network(
                    image.toString(),
                    width: 48,
                    height: 48,
                    fit: BoxFit.cover,
                    excludeFromSemantics: true,
                    errorBuilder: (context, error, stack) => Container(
                      width: 48,
                      height: 48,
                      color: scheme.surfaceContainerHighest,
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _EmptyState extends StatelessWidget {
  const _EmptyState({required this.strings});

  final PusheeInboxStrings strings;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.all(32),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            Icons.inbox_outlined,
            size: 48,
            color: theme.colorScheme.onSurfaceVariant,
          ),
          const SizedBox(height: 12),
          Text(strings.emptyTitle, style: theme.textTheme.titleMedium),
          const SizedBox(height: 4),
          Text(
            strings.emptyMessage,
            textAlign: TextAlign.center,
            style: theme.textTheme.bodyMedium?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }
}

class _ErrorState extends StatelessWidget {
  const _ErrorState({required this.strings, required this.onRetry});

  final PusheeInboxStrings strings;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.all(32),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            Icons.error_outline,
            size: 48,
            color: theme.colorScheme.onSurfaceVariant,
          ),
          const SizedBox(height: 12),
          Text(strings.errorTitle, style: theme.textTheme.titleMedium),
          const SizedBox(height: 4),
          Text(
            strings.errorMessage,
            textAlign: TextAlign.center,
            style: theme.textTheme.bodyMedium?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 12),
          FilledButton.tonal(onPressed: onRetry, child: Text(strings.retry)),
        ],
      ),
    );
  }
}
