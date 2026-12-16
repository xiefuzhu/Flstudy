/// 应用元信息与版本常量（须与 pubspec.yaml 的 version 保持一致，CI 会自动校验）。
abstract final class AppInfo {
  static const String name = 'Flstudy';
  static const String version = '0.1.10';
  static const String githubOwner = 'xiefuzhu';
  static const String githubRepo = 'Flstudy';

  static String get releasesPageUrl =>
      'https://github.com/$githubOwner/$githubRepo/releases';

  static Uri get latestReleaseApiUri =>
      Uri.https('api.github.com', '/repos/$githubOwner/$githubRepo/releases/latest');

  static Uri get releasesListApiUri =>
      Uri.https('api.github.com', '/repos/$githubOwner/$githubRepo/releases', {'per_page': '10'});
}
