# Flstudy

学习工作台整合版客户端与自托管同步服务，面向「Android 客户端架构成长计划」（24 周 / 168 天），融合今日任务推进、闪卡间隔复习、离线 Markdown 知识库（全文搜索 + 原文引用 RAG）以及双账号实时同步。

## 主要模块

- **今日**：上海时间（固定 `UTC+8`，每日 04:00 换日）进度推算、落后天数提示、推迟一天（168 天内最多 3 次，换日前可撤销）、核心目标与 Todo（闪卡类自动推导）、独立确认验收、独立编码计时、代码提交 AI 审查与 AI 学习助手。
- **闪卡**：卡组与卡片管理、翻面抽背、间隔复习排程、每日 10 张新卡与代码审查追加卡独立计数，支持从旧版 `mc00Flash` 完整备份（`.json`）迁入卡组、卡片、标签、`dueAtMs` 排程与历史。
- **知识库**：本地 Markdown 文档库与 `.fldoc.zip` 资料包导入/导出、全文搜索与带原文引用的文档问答。
- **路线**：导入并预览 168 天 Markdown 路线（内置测试样例），对比原计划与实际验收状态；后续课程仅预览不可提前验收。
- **成长**：查看验收记录、推迟记录、独立编码与代码审查、近 14 天复习统计、算法训练与线下模拟面试登记。
- **跨端实时同步（`server/`）**：自托管 Node.js + PostgreSQL 服务，支持双账号隔离、一次性配对码绑定/撤销设备、SSE 实时变更通知、每日 04:00 预生成新卡与代码审查追加卡。

## 客户端开发与验证

需要 Flutter `3.50.1`（Dart SDK `^3.14.0`）。

```bash
flutter pub get
flutter analyze
flutter test
```

### 平台构建

> 注意：在 Windows 上执行 Release AOT 构建时，请将仓库检出到**纯 ASCII 路径**（例如 `D:\workspace\Flstudy`），以避免 Flutter `gen_snapshot.exe` 在非 ASCII 路径下的已知编码问题。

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
