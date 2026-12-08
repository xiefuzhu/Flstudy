# 学习工作台同步与 AI 服务

自托管 Node.js + PostgreSQL 服务，为整合版客户端（Windows / macOS / Android）提供双账号隔离同步、SSE 实时变更通知、每日 04:00 新卡预生成、代码审查追加卡与追赶建议。

## 1. 配置并启动 Compose

```bash
cp .env.example .env
# 编辑 .env：设置 POSTGRES_PASSWORD、MODEL_PROVIDER、MODEL_BASE_URL、MODEL_API_KEY、MODEL_NAME
docker compose up -d --build
```

核对迁移和健康检查（服务启动时自动执行 `migrations/*.sql`）：

```bash
curl -fsS http://127.0.0.1:8787/healthz
```

返回 `{"status":"ready","migrations":["001_learning.sql"],...}` 表示数据库就绪且迁移完成。服务每分钟检查一次上海学习日（固定 UTC+8，每日 04:00 换日），在换日后自动为每个账号预生成 10 张当日新卡。

## 2. 配置 HTTPS 与 SSE 反向代理

在 Nginx / Caddy 前置 HTTPS 入口，并对 `/v1/events` 关闭缓冲，确保 SSE 通知即时送达客户端：

```nginx
location / {
    proxy_pass http://127.0.0.1:8787;
    proxy_http_version 1.1;
    proxy_set_header Host $host;
    proxy_set_header Connection "";
    proxy_buffering off;
    proxy_cache off;
    proxy_read_timeout 3600s;
}
```

## 3. 创建双账号与配对设备

通过管理脚本创建本人与朋友两个账号并签发一次性短期配对码：

```bash
docker compose exec api node scripts/device.mjs create-account me "本人"
docker compose exec api node scripts/device.mjs create-account friend "朋友"

# 为本人签发 10 分钟有效的一次性配对码（配对码只在终端显示一次，不写入日志）
docker compose exec api node scripts/device.mjs pair-code me 10

# 查看已绑定设备与最近活跃时间
docker compose exec api node scripts/device.mjs list

# 撤销遗失或淘汰的设备（立即断开该设备 SSE 连接并拒绝后续请求）
docker compose exec api node scripts/device.mjs revoke <设备ID>
```

在客户端「设置」中输入服务 HTTPS 地址和配对码完成绑定。旧闪卡备份导入一个设备后，同账号其他设备将通过 SSE 自动同步相同的复习状态；另一账号数据与通知完全隔离。

## 4. 备份、恢复与升级

### 逻辑备份与恢复演练

```bash
# 导出备份
docker compose exec -T postgres pg_dump -U "${POSTGRES_USER:-learning}" -d "${POSTGRES_DB:-learning}" -Fc > learning-$(date +%Y%m%d).dump

# 在测试库恢复验证
docker compose exec -T postgres createdb -U "${POSTGRES_USER:-learning}" learning_restore_test
docker compose exec -T postgres pg_restore -U "${POSTGRES_USER:-learning}" -d learning_restore_test --no-owner < learning-$(date +%Y%m%d).dump
docker compose exec -T postgres psql -U "${POSTGRES_USER:-learning}" -d learning_restore_test -c "SELECT count(*) FROM records;"
docker compose exec -T postgres dropdb -U "${POSTGRES_USER:-learning}" learning_restore_test
```

### 服务升级步骤

1. 记录当前已应用迁移：`docker compose exec postgres psql -U learning -d learning -c "SELECT * FROM schema_migrations ORDER BY name;"`
2. 先完成上述数据库备份。
3. 在测试环境启动新镜像验证迁移与 `/healthz`。
4. 更新生产镜像：`docker compose up -d --build`。

## 5. 本地测试

```bash
npm install
npm test
```

测试使用真实 PostgreSQL 17 进程（来自 `embedded-postgres` 开发依赖）并通过 `node --test --test-reporter=tap` 运行。运行日志仅记录请求标识、路径、状态码和错误摘要，不记录模型密钥、配对码、设备令牌或用户提交的代码正文。
