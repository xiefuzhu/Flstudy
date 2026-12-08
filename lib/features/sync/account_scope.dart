import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'account_spaces.dart';

final accountSpacesProvider = Provider<AccountSpaces?>((ref) => null);
final accountSpaceProvider = Provider<AccountSpace?>((ref) => null);

/// 资料仍在写入磁盘时延后换账号或移除账号，避免旧任务重建已移除的目录。
final accountTransfersProvider = Provider<AccountTransfers>(
  (ref) => AccountTransfers(),
);

class AccountTransfers {
  int _running = 0;
  bool get inProgress => _running > 0;

  Future<T> run<T>(Future<T> Function() action) async {
    _running++;
    try {
      return await action();
    } finally {
      _running--;
    }
  }
}
