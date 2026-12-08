#!/usr/bin/env node
// 管理脚本：创建学习账号、签发一次性配对码、列出与撤销设备。直接连接 DATABASE_URL。
//   node scripts/device.mjs create-account me "本人"
//   node scripts/device.mjs pair-code me [有效分钟数]
//   node scripts/device.mjs list
//   node scripts/device.mjs revoke <设备ID>
import { createAccount, issuePairingCode, revokeDevice } from '../src/auth.mjs';
import { loadConfig } from '../src/config.mjs';
import { createPool, migrate } from '../src/db.mjs';

const [cmd, ...args] = process.argv.slice(2);
const config = loadConfig();
const pool = createPool(config.databaseUrl);

const usage = `用法：
  device.mjs create-account <账号ID> <显示名>
  device.mjs pair-code <账号ID> [有效分钟数，默认 ${config.pairCodeTtlMinutes}]
  device.mjs list
  device.mjs revoke <设备ID>`;

try {
  await migrate(pool);
  switch (cmd) {
    case 'create-account': {
      if (args.length < 2) throw new Error(usage);
      const a = await createAccount(pool, args[0], args[1]);
      console.log(`已创建账号 ${a.id}（${a.name}）`);
      break;
    }
    case 'pair-code': {
      if (args.length < 1) throw new Error(usage);
      const ttl = args[1] ? Number.parseInt(args[1], 10) : config.pairCodeTtlMinutes;
      const { code, expiresAt } = await issuePairingCode(pool, args[0], ttl);
      // 配对码只在终端显示一次，不写入日志
      console.log(`账号 ${args[0]} 的配对码：${code}（${expiresAt.toISOString()} 前有效，仅可使用一次）`);
      break;
    }
    case 'list': {
      const r = await pool.query(
        `SELECT a.id AS account, a.name, d.id AS device, d.name AS device_name, d.created_at, d.last_seen_at, d.revoked_at
         FROM accounts a LEFT JOIN devices d ON d.account_id = a.id ORDER BY a.id, d.created_at`,
      );
      console.table(r.rows);
      break;
    }
    case 'revoke': {
      if (args.length < 1) throw new Error(usage);
      console.log((await revokeDevice(pool, args[0])) ? `已撤销设备 ${args[0]}` : '设备不存在或已撤销');
      break;
    }
    default:
      throw new Error(usage);
  }
} catch (e) {
  console.error(e.message);
  process.exitCode = 1;
} finally {
  await pool.end();
}
