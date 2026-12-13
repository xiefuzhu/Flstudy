import 'dart:convert';
import 'dart:math';

import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/platform_text_menu.dart';
import '../../app/providers.dart';
import '../sync/account_scope.dart';
import '../sync/sync_controller.dart';
import 'library_sync_store.dart';

typedef _Json = Map<String, Object?>;

Future<void> showShareComposer(
  BuildContext context,
  WidgetRef ref, {
  String? routeVersion,
  String? directory,
}) async {
  final session = ref.read(syncControllerProvider);
  final token = session.activeToken;
  final space = ref.read(accountSpaceProvider);
  if (space == null || token == null) {
    ref.read(noticeProvider.notifier).show('请先绑定同步账号', isError: true);
    return;
  }
  final docs = LibrarySyncStore(
    directory: space.directory,
    accountId: space.accountId,
  ).documents(directory: directory);
  if (routeVersion == null && docs.isEmpty) {
    ref.read(noticeProvider.notifier).show('请先将要分享的资料同步到账号', isError: true);
    return;
  }
  final client = ref.read(syncClientProvider);
  final url = session.status.serverUrl;
  await showDialog<void>(
    context: context,
    builder: (_) => _ShareComposer(
      routeVersion: routeVersion,
      documents: docs,
      request: (path, body) =>
          client.jsonRequest(url, 'POST', path, token: token, body: body),
      current: () => session.isActive,
    ),
  );
}

class _ShareComposer extends StatefulWidget {
  const _ShareComposer({
    required this.routeVersion,
    required this.documents,
    required this.request,
    required this.current,
  });
  final String? routeVersion;
  final List<
    ({String libraryId, String libraryName, String fileId, String path})
  >
  documents;
  final Future<_Json> Function(String path, _Json body) request;
  final bool Function() current;

  @override
  State<_ShareComposer> createState() => _ShareComposerState();
}

class _ShareComposerState extends State<_ShareComposer> {
  final _recipient = TextEditingController();
  final _selected = <(String, String)>{};
  _Json? _preview;
  _Json? _confirmedBody;
  String? _op;
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    _recipient.dispose();
    super.dispose();
  }

  _Json get _selection {
    final files = <String, List<String>>{};
    for (final (lib, file) in _selected) {
      files.putIfAbsent(lib, () => []).add(file);
    }
    return {
      'recipient_id': _recipient.text.trim(),
      if (widget.routeVersion case final String route)
        'route_version_id': route,
      'selected_documents': [
        for (final entry in files.entries)
          {'library_id': entry.key, 'file_ids': entry.value},
      ],
    };
  }

  Future<void> _submit({required bool send}) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      if (!widget.current()) throw const SyncBindingChanged();
      final body = _selection;
      if (send) {
        await widget.request('/v1/shares/invite', {
          ..._confirmedBody!,
          'op_id': _op,
          'preview_token': _preview!['preview_token'],
        });
        if (mounted && widget.current()) Navigator.of(context).pop();
      } else {
        final preview = await widget.request('/v1/shares/preview', body);
        if (!mounted || !widget.current()) return;
        final random = Random.secure();
        setState(() {
          _preview = preview;
          _confirmedBody = body;
          _op = base64UrlEncode(
            List<int>.generate(18, (_) => random.nextInt(256)),
          ).replaceAll('=', '');
          if (_op!.startsWith('-') || _op!.startsWith('_')) _op = 'share-$_op';
        });
      }
    } catch (e) {
      if (mounted && widget.current()) setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _changed() {
    _confirmedBody = null;
    _op = null;
  }

  void _toggleFile(String lib, String file, bool select) {
    setState(() {
      if (select) {
        _selected.add((lib, file));
      } else {
        _selected.remove((lib, file));
      }
      _changed();
    });
  }

  @override
  Widget build(BuildContext context) {
    final route = _preview?['route'] as Map?;
    final references = (route?['references'] as List? ?? const []).cast<Map>();
    final ready = _preview != null && _confirmedBody != null;
    final screen = MediaQuery.sizeOf(context);
    final maxDialogWidth = (screen.width - 32).clamp(280.0, 560.0);
    final maxDialogHeight = (screen.height - 48).clamp(320.0, 720.0);
    return ContentDialog(
      constraints: BoxConstraints(
        maxWidth: maxDialogWidth,
        maxHeight: maxDialogHeight,
      ),
      title: Text(widget.routeVersion == null ? '分享文档' : '分享路线'),
      content: PlatformSelectionArea(
        child: SizedBox(
          width: double.infinity,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const Text('接收账号 ID'),
                const SizedBox(height: 4),
                TextBox(
                  controller: _recipient,
                  selectionControls: platformTextSelectionControls(),
                  magnifierConfiguration: platformTextMagnifierConfiguration(),
                  contextMenuBuilder: platformTextContextMenuBuilder,
                  enabled: !_busy,
                  onChanged: (_) => setState(_changed),
                ),
              const SizedBox(height: 12),
              if (widget.routeVersion != null && references.isEmpty)
                const Text('先预览路线，查看可随路线发送的引用。'),
              if (widget.routeVersion == null)
                for (final doc in widget.documents)
                  _fileChoice(
                    doc.libraryId,
                    doc.fileId,
                    '${doc.libraryName} · ${doc.path}',
                  ),
              if (widget.routeVersion != null)
                for (final entry in references)
                  if (entry['source_library_id'] is String &&
                      entry['source_file_id'] is String)
                    _fileChoice(
                      entry['source_library_id'] as String,
                      entry['source_file_id'] as String,
                      '${entry['reference']}',
                    )
                  else
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 3),
                      child: Text(
                        '${entry['reference']} · 未随路线共享',
                        softWrap: true,
                      ),
                    ),
              if (ready) ...[
                const SizedBox(height: 10),
                if (route != null) Text('路线 · ${route['title']}', softWrap: true),
                for (final lib in (_preview!['libraries'] as List).cast<Map>())
                  for (final file in (lib['files'] as List).cast<Map>())
                    Text(
                      '${file['kind'] == 'attachment' ? '附件' : '正文'} · ${lib['name']} / ${file['path']}',
                      softWrap: true,
                    ),
                Text('合计 ${_preview!['total_bytes']} 字节'),
              ],
                if (_error != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Text(
                      _error!,
                      style: TextStyle(color: Colors.red),
                      softWrap: true,
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
      actions: [
        Button(
          onPressed: _busy ? null : () => Navigator.of(context).pop(),
          child: const Text('关闭'),
        ),
        Button(
          onPressed:
              _busy ||
                  _recipient.text.trim().isEmpty ||
                  (widget.routeVersion == null && _selected.isEmpty)
              ? null
              : () => _submit(send: false),
          child: const Text('预览'),
        ),
        FilledButton(
          onPressed: ready && !_busy ? () => _submit(send: true) : null,
          child: Text(_busy ? '处理中…' : '发送邀请'),
        ),
      ],
    );
  }

  Widget _fileChoice(String lib, String file, String label) {
    final checked = _selected.contains((lib, file));
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 1),
            child: Checkbox(
              checked: checked,
              onChanged: _busy
                  ? null
                  : (on) => _toggleFile(lib, file, on == true),
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: MouseRegion(
              cursor: _busy
                  ? SystemMouseCursors.basic
                  : SystemMouseCursors.click,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: _busy ? null : () => _toggleFile(lib, file, !checked),
                child: Text(label, softWrap: true),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

Future<void> showShareInbox(BuildContext context, WidgetRef ref) async {
  final session = ref.read(syncControllerProvider);
  final token = session.activeToken;
  if (token == null) return;
  final client = ref.read(syncClientProvider);
  Future<_Json> request(String method, String path, {_Json? body}) =>
      client.jsonRequest(
        session.status.serverUrl,
        method,
        path,
        token: token,
        body: body,
      );
  try {
    final invites = <Map>[];
    int? before;
    do {
      final response = await request('GET',
          '/v1/shares/inbox?pending=1&limit=100${before == null ? '' : '&before=$before'}');
      if (!context.mounted || !session.isActive) return;
      invites.addAll((response['invites'] as List).cast<Map>().where((row) => row['status'] == 'pending'));
      final next = response['next_before'] as int?;
      if (next != null && (next < 0 || (before != null && next >= before))) {
        throw const FormatException('分享邀请分页游标无效');
      }
      before = next;
    } while (before != null);
    final id = await showDialog<String>(
      context: context,
      builder: (ctx) {
        final screen = MediaQuery.sizeOf(ctx);
        final maxDialogWidth = (screen.width - 32).clamp(280.0, 520.0);
        final maxDialogHeight = (screen.height - 48).clamp(320.0, 680.0);
        return ContentDialog(
          constraints: BoxConstraints(
            maxWidth: maxDialogWidth,
            maxHeight: maxDialogHeight,
          ),
          title: const Text('分享邀请'),
          content: PlatformSelectionArea(
            child: SizedBox(
              width: double.infinity,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (invites.isEmpty) const Text('暂无待接收的分享'),
                  if (invites.isNotEmpty)
                    Flexible(
                      child: ListView(
                        shrinkWrap: true,
                        children: [
                          for (final invite in invites)
                            Padding(
                              padding: const EdgeInsets.only(bottom: 10),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text('来自 ${invite['sender_id']}', softWrap: true),
                                  if (invite['route'] case final Map route)
                                    Text('路线 · ${route['title']}', softWrap: true),
                                  for (final lib
                                      in (invite['libraries'] as List).cast<Map>())
                                    Text(
                                      '${lib['name']} · ${(lib['files'] as List).length} 个文件',
                                      softWrap: true,
                                    ),
                                  Text('${invite['total_bytes']} 字节'),
                                  const SizedBox(height: 4),
                                  Button(
                                    onPressed: () =>
                                        Navigator.of(ctx)
                                            .pop(invite['invite_id'] as String),
                                    child: const Text('接受副本'),
                                  ),
                                ],
                              ),
                            ),
                        ],
                      ),
                    ),
                ],
              ),
            ),
          ),
          actions: [
            Button(
              onPressed: () => Navigator.of(ctx).pop(),
              child: const Text('关闭'),
            ),
          ],
        );
      },
    );
    if (id == null || !context.mounted || !session.isActive) return;
    await request('POST', '/v1/shares/accept', body: {'invite_id': id});
    if (!context.mounted || !session.isActive) return;
    await session.syncNow();
    if (context.mounted && session.isActive) {
      ref.read(noticeProvider.notifier).show('已接受分享。路线可在「路线」页选择开始日，资料正在同步。');
    }
  } catch (e) {
    if (context.mounted && session.isActive) {
      ref.read(noticeProvider.notifier).show('分享请求失败：$e', isError: true);
    }
  }
}
