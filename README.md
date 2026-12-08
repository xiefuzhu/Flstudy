# Flstudy

Flstudy 是面向 Windows、macOS 和 Android 的学习工作台。可以离线阅读 Markdown、执行学习路线和复习闪卡，也可以配对到自托管服务，在同一账号的设备间同步进度、资料和问答。

## 主要模块

- **今日**：按上海时间（`UTC+8`，每日 04:00 换日）显示当前任务、Todo 和落后天数。每个路线实例累计最多推迟 3 天，当天换日前可撤销；支持任务验收、独立编码计时和 AI 代码审查。
- **闪卡**：管理卡组、翻面抽背并按间隔排程复习。每日新卡与代码审查追加卡单独计数；可从旧版 `mc00Flash` 的 JSON 备份迁入卡片、标签、到期时间和复习历史。
- **知识库**：导入 Markdown 目录或 `.fldoc.zip` 资料包，全文搜索，并从问答引用跳回原文。账号内同步正文、附件、阅读位置和已完成的问答；文件传输中断后可续传。向量索引默认按需启用。
- **路线**：导入学习日从第 1 天起连续编号的 Markdown 路线，168 天只是内置样例。同一版本可多次开始，各实例独立保存进度；修订时可预览任务对应关系并保留旧验收记录。
- **成长**：回顾验收摘要、推迟记录、编码与代码审查、近 14 天复习统计、算法训练和模拟面试记录。
- **账号与分享**：通过配对码绑定设备，按账号隔离本机数据。可向指定账号分享路线和选中的资料；对方接受后得到独立副本，不会收到发送者的学习进度或私有问答，也不会自动开始路线。

## 客户端开发与验证

以下命令在包含 `pubspec.yaml` 的项目根目录运行。使用 Flutter `3.50.1`（Dart SDK `^3.14.0`）；如果装有多套 SDK，先用 `flutter --version` 核对，Windows 下可用 `where.exe flutter` 查看命令实际来自哪个目录。

```bash
flutter pub get
flutter analyze
flutter test --no-pub --concurrency=1
```

### 在 Windows 上手动调试

运行 `flutter run -d windows` 会以 Debug 模式构建并打开应用。保持终端开启：修改并保存 Dart 代码后按 `r` 热重载，按 `R` 热重启，按 `q` 退出。

如果只想构建、稍后双击打开，在 PowerShell 里运行：

```powershell
flutter build windows --debug
explorer.exe '.\build\windows\x64\runner\Debug'
```

构建成功后，双击该目录的 `flstudy.exe`。移动或分发时需保留同目录的 DLL 和 `data` 文件夹，不要只复制 EXE。

### 平台构建

Windows Release AOT 构建建议使用纯 ASCII 路径（例如 `D:\workspace\Flstudy`），以避免 `gen_snapshot.exe` 在非 ASCII 路径下的编码问题。Windows Release 产物位于 `build/windows/x64/runner/Release/`；下列 Android 命令生成 `build/app/outputs/flutter-apk/app-release.apk`。

```bash
# Windows x64
flutter build windows --release

# Android arm64-v8a
flutter build apk --release --target-platform android-arm64

# macOS arm64（需在配备 Xcode 的 macOS 环境构建）
flutter build macos --release
```

## 自托管同步服务（`server/`）

详见 [server/README.md](server/README.md)。

```bash
cd server
cp .env.example .env
# 编辑 .env 配置数据库密码与模型参数后启动
docker compose up -d --build
```

本地测试（使用真实嵌入式 PostgreSQL 17）：

```bash
cd server
npm install
npm test
```
