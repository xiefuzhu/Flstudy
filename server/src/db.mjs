// 数据库连接、迁移与事务工具。
import { readdir, readFile } from 'node:fs/promises';
import { fileURLToPath } from 'node:url';
import path from 'node:path';
import pg from 'pg';

const MIGRATIONS_DIR = path.join(path.dirname(fileURLToPath(import.meta.url)), '..', 'migrations');

// BIGINT（游标）按数字返回；游标远小于 2^53。
pg.types.setTypeParser(20, (v) => Number.parseInt(v, 10));

export function createPool(databaseUrl, max = 16) {
  const pool = new pg.Pool({ connectionString: databaseUrl, max });
  // 空闲连接中断时 pg 会自动将其移出池；避免未处理的 error 导致进程退出。
  pool.on('error', (e) => console.error('数据库空闲连接中断', e.code ?? 'connection_error'));
  return pool;
}

/** 独立连接监听设备撤销，重连后关闭旧的 SSE，让设备重新鉴权并补拉。 */
export async function listenForRevocation(databaseUrl, hub, log) {
  let timer;
  let current;
  let stopped = false;
  const start = async () => {
    const client = new pg.Client({ connectionString: databaseUrl, connectionTimeoutMillis: 5000 });
    current = client;
    function retry() {
      if (stopped || client !== current) return;
      current = null;
      hub.disconnectAll();
      client.end().catch(() => {});
      log({ msg: 'revocation_listener_interrupted' });
      timer = setTimeout(() => start().catch(() => {}), 2000);
      timer.unref();
    }
    client.on('error', retry);
    client.on('end', retry);
    client.on('notification', (event) => {
      if (event.channel === 'device_revoked') hub.closeDevice(event.payload);
    });
    try {
      await client.connect();
      await client.query('LISTEN device_revoked');
      hub.disconnectAll();
    } catch (error) {
      retry();
      throw error;
    }
  };
  const close = async () => {
    stopped = true;
    clearTimeout(timer);
    await current?.end().catch(() => {});
  };
  try {
    await start();
  } catch (error) {
    await close();
    throw error;
  }
  return close;
}

/** 按文件名顺序执行未应用的迁移，返回当前已应用的迁移列表。 */
export async function migrate(pool) {
  const client = await pool.connect();
  try {
    await client.query('SELECT pg_advisory_lock(424242)');
    await client.query(`CREATE TABLE IF NOT EXISTS schema_migrations (
      name TEXT PRIMARY KEY, applied_at TIMESTAMPTZ NOT NULL DEFAULT now())`);
    const done = new Set((await client.query('SELECT name FROM schema_migrations')).rows.map((r) => r.name));
    const files = (await readdir(MIGRATIONS_DIR)).filter((f) => f.endsWith('.sql')).sort();
    for (const f of files) {
      if (done.has(f)) continue;
      const sql = await readFile(path.join(MIGRATIONS_DIR, f), 'utf8');
      await client.query('BEGIN');
      try {
        await client.query(sql);
        await client.query('INSERT INTO schema_migrations(name) VALUES ($1)', [f]);
        await client.query('COMMIT');
      } catch (e) {
        await client.query('ROLLBACK');
        throw new Error(`迁移 ${f} 失败: ${e.message}`);
      }
    }
    return (await client.query('SELECT name FROM schema_migrations ORDER BY name')).rows.map((r) => r.name);
  } finally {
    await client.query('SELECT pg_advisory_unlock(424242)').catch(() => {});
    client.release();
  }
}

/** 在一个事务中执行 fn(client)。 */
export async function withTx(pool, fn) {
  const client = await pool.connect();
  try {
    await client.query('BEGIN');
    const r = await fn(client);
    await client.query('COMMIT');
    return r;
  } catch (e) {
    await client.query('ROLLBACK').catch(() => {});
    throw e;
  } finally {
    client.release();
  }
}

/** 锁定账号行并分配下一个变更游标。必须在事务内调用。 */
export async function nextSeq(client, accountId) {
  const r = await client.query('UPDATE accounts SET seq = seq + 1 WHERE id = $1 RETURNING seq', [accountId]);
  if (r.rowCount === 0) throw new Error('账号不存在');
  return r.rows[0].seq;
}

/** 写入一条记录的新版本（插入或更新），返回 {version, seq}。必须在事务内调用。 */
export async function writeRecord(client, { accountId, entity, recordId, data, deleted = false, deviceId = null }) {
  const seq = await nextSeq(client, accountId);
  const r = await client.query(
    `INSERT INTO records(account_id, entity, record_id, data, version, deleted, seq, updated_by)
     VALUES ($1, $2, $3, $4, 1, $5, $6, $7)
     ON CONFLICT (account_id, entity, record_id) DO UPDATE
       SET data = EXCLUDED.data, version = records.version + 1, deleted = EXCLUDED.deleted,
           seq = EXCLUDED.seq, updated_at = now(), updated_by = EXCLUDED.updated_by
     RETURNING version, seq`,
    [accountId, entity, recordId, data == null ? null : JSON.stringify(data), deleted, seq, deviceId],
  );
  return r.rows[0];
}

export async function getRecord(client, accountId, entity, recordId, { forUpdate = false } = {}) {
  const r = await client.query(
    `SELECT data, version, deleted FROM records WHERE account_id=$1 AND entity=$2 AND record_id=$3${forUpdate ? ' FOR UPDATE' : ''}`,
    [accountId, entity, recordId],
  );
  return r.rows[0] ?? null;
}

export async function listRecords(client, accountId, entity, { includeDeleted = false } = {}) {
  const r = await client.query(
    `SELECT record_id, data, version, deleted FROM records WHERE account_id=$1 AND entity=$2${includeDeleted ? '' : ' AND NOT deleted'}`,
    [accountId, entity],
  );
  return r.rows;
}

// 命令行：node src/db.mjs migrate
if (process.argv[1] && fileURLToPath(import.meta.url) === path.resolve(process.argv[1]) && process.argv[2] === 'migrate') {
  const { loadConfig } = await import('./config.mjs');
  const pool = createPool(loadConfig().databaseUrl);
  try {
    const applied = await migrate(pool);
    console.log(JSON.stringify({ msg: 'migrated', applied }));
  } finally {
    await pool.end();
  }
}
