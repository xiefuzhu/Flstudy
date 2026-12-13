// 账号私有文件传输及知识库清单同步；文件内容与清单分开发布。
import { createHash, randomUUID } from 'node:crypto';
import { link, lstat, mkdir, open, stat, unlink } from 'node:fs/promises';
import path from 'node:path';
import { pipeline } from 'node:stream/promises';

import { nextSeq, withTx } from './db.mjs';
import { AccountScheduler, blobMaintenance, mapLimited } from './task_scheduler.mjs';

const SHA256 = /^[0-9a-f]{64}$/u;
const ID = /^[A-Za-z0-9][A-Za-z0-9_-]{0,119}$/u;
const INVALID_TEXT = /[\p{Cc}\p{Cs}]/u;
const INVALID_SEGMENT = /[<>:"|?*\\]/u;
const DEVICE_NAME = /^(?:con|prn|aux|nul|conin\$|conout\$|(?:com|lpt)[1-9¹²³])(?:\.|$)/iu;
const TRASH_MS = 30 * 86400000;
const GC_BATCH_SIZE = 500;
const BLOB_PREFIX = '/v1/library/blob/';

const digest = (s) => createHash('sha256').update(s).digest('hex');
const isSha = (s) => typeof s === 'string' && s.length === 64 && SHA256.test(s);
const isId = (s) => typeof s === 'string' && ID.test(s) && !INVALID_TEXT.test(s);
const isInt = (n) => Number.isSafeInteger(n) && n >= 0;
const isObject = (o) => o !== null && typeof o === 'object' && !Array.isArray(o);

export class LibraryError extends Error {
  constructor(message, status = 400, code = 'invalid_request', details) {
    super(message);
    Object.assign(this, { status, code, details });
  }
}

export function isLibraryPath(p) {
  return typeof p === 'string' && p.length > 0 && !INVALID_TEXT.test(p) && Buffer.byteLength(p) <= 1024 &&
    p.split('/').every((s) => s && !/[. ]$/u.test(s) && !INVALID_SEGMENT.test(s) &&
      !DEVICE_NAME.test(s.replace(/ +(?=\.)/u, '')) && Buffer.byteLength(s) <= 255);
}

const pathKey = (p) => p.toLowerCase().normalize('NFC');

function parseOperation(kind, input, limit = 2000) {
  if (!isObject(input) || !isId(input.op_id) || !isId(input.library_id) || !isInt(input.base_version)) {
    throw new LibraryError('op_id、library_id 或 base_version 无效');
  }
  const { op_id, library_id, base_version } = input;
  const op = { op_id, library_id, base_version };
  if (kind !== 'commit') return op;
  const { name, upserts, deletes } = input;
  if (typeof name !== 'string' || !name.trim() || Buffer.byteLength(name) > 240 || INVALID_TEXT.test(name)) {
    throw new LibraryError('库名称无效');
  }
  if (!Array.isArray(upserts) || !Array.isArray(deletes) || upserts.length + deletes.length > limit) {
    throw new LibraryError(`upserts/deletes 应为数组，单次最多变更 ${limit} 个文件`);
  }
  const ids = new Set();
  const keys = new Set();
  const files = upserts.map((f) => {
    if (!isObject(f) || !isId(f.id) || ids.has(f.id) || !isLibraryPath(f.path) || !isSha(f.sha256) || !isInt(f.size)) {
      throw new LibraryError('文件 ID、路径、摘要或大小无效');
    }
    const key = pathKey(f.path);
    if (keys.has(key)) throw new LibraryError('清单包含重复路径', 409, 'path_conflict');
    keys.add(key);
    ids.add(f.id);
    return { id: f.id, path: f.path, sha256: f.sha256, size: f.size };
  });
  for (const key of keys) {
    for (let i = key.indexOf('/'); i >= 0; i = key.indexOf('/', i + 1)) {
      if (keys.has(key.slice(0, i))) throw new LibraryError('文件路径同时被用作目录', 409, 'path_conflict');
    }
  }
  for (const id of deletes) {
    if (!isId(id) || ids.has(id)) throw new LibraryError('删除 ID 无效、重复或与 upserts 重叠');
    ids.add(id);
  }
  return { ...op, name, upserts: files, deletes };
}

// 大清单由线程池统一校验所有片段的文件 ID、路径冲突和内容指纹。
export function prepareManifest(input, staged = false) {
  const op = parseOperation('commit', input, staged ? 50000 : 2000);
  return {
    op,
    fingerprint: digest(JSON.stringify({ kind: 'commit', op })),
    rows: JSON.stringify(op.upserts.map((f) => ({ ...f, path_key: pathKey(f.path) }))),
  };
}

/** 单区间：闭区间、开放结尾或后缀；无效或不可满足时返回 null。 */
export function parseRange(value, size) {
  const m = /^bytes=(\d*)-(\d*)$/u.exec(value);
  if (!m || (!m[1] && !m[2]) || !size) return null;
  const last = BigInt(size - 1);
  if (!m[1]) {
    const suffix = BigInt(m[2]);
    return suffix ? { start: Number(suffix > last ? 0n : last + 1n - suffix), end: Number(last) } : null;
  }
  const start = BigInt(m[1]);
  const end = m[2] ? BigInt(m[2]) : last;
  return start > last || end < start ? null : { start: Number(start), end: Number(end > last ? last : end) };
}

function state(id, row) {
  return {
    library_id: id,
    version: row?.version ?? 0,
    name: row?.name ?? null,
    deleted: row == null || row.trashed_at != null,
    trashed_at: row?.trashed_at ?? null,
    expires_at: row?.expires_at ?? null,
  };
}

function integerParam(value, fallback, name) {
  if (value == null) return fallback;
  if (!/^\d+$/u.test(value) || /\s/u.test(value) || !isInt(Number(value))) throw new LibraryError(`${name} 无效`);
  return Number(value);
}

export function createLibrarySync({ pool, directory, maxBlobBytes, now, onChange, workers, files = new AccountScheduler(8) }) {
  const blobDir = (account) => path.join(directory, digest(account));
  const blobPath = (account, sha) => path.join(blobDir(account), sha);

  async function putBlob(req, account, sha) {
    const contentLength = req.headers['content-length'];
    if (contentLength != null && Number(contentLength) > maxBlobBytes) {
      throw new LibraryError('文件超过上传上限', 413, 'blob_too_large');
    }
    const dir = blobDir(account);
    await mkdir(dir, { recursive: true, mode: 0o700 });
    const temp = path.join(dir, `.upload-${randomUUID()}`);
    const file = await open(temp, 'wx', 0o600);
    let size = 0;
    // 小文件就地增量计算，较大文件和未知长度的流由工作线程只读校验临时文件。
    const hash = !workers || Number(contentLength) <= 65536 ? createHash('sha256') : null;
    try {
      try {
        for await (const chunk of req.iterator({ destroyOnReturn: false })) {
          size += chunk.length;
          if (size > maxBlobBytes) throw new LibraryError('文件超过上传上限', 413, 'blob_too_large');
          hash?.update(chunk);
          for (let offset = 0; offset < chunk.length;) {
            const { bytesWritten } = await file.write(chunk, offset, chunk.length - offset);
            if (!bytesWritten) throw new Error('文件写入未完成');
            offset += bytesWritten;
          }
        }
        if (!req.complete) throw new LibraryError('上传未完成');
        await file.sync();
      } finally {
        await file.close();
      }
      const actual = hash ? hash.digest('hex') : await workers.run(account, { kind: 'digest', filename: temp });
      if (actual !== sha) throw new LibraryError('文件内容摘要不匹配', 422, 'digest_mismatch');
      return await blobMaintenance.run(account, async () => {
        // 同卷硬链接不会覆盖已发布内容，上传临时文件独立于 GC。
        await link(temp, blobPath(account, sha)).catch((e) => { if (e.code !== 'EEXIST') throw e; });
        const saved = await stat(blobPath(account, sha));
        if (!saved.isFile() || saved.size !== size) throw new Error('已发布的文件大小不匹配');
        await pool.query(`INSERT INTO library_blobs(account_id, sha256, size, upload_pending) VALUES ($1,$2,$3,TRUE)
          ON CONFLICT (account_id, sha256) DO UPDATE SET upload_pending=TRUE`, [account, sha, size]);
        return { sha256: sha, size };
      });
    } finally {
      await unlink(temp).catch((e) => { if (e.code !== 'ENOENT') throw e; });
    }
  }

  async function sendBlob(req, res, account, sha) {
    const found = await pool.query('SELECT size FROM library_blobs WHERE account_id=$1 AND sha256=$2', [account, sha]);
    const size = found.rows[0]?.size;
    const missing = () => new LibraryError('文件不存在', 404, 'blob_not_found');
    if (size == null) throw missing();
    const handle = await open(blobPath(account, sha), 'r').catch((e) => { if (e.code === 'ENOENT') throw missing(); throw e; });
    try {
      const info = await handle.stat();
      if (!info.isFile() || info.size !== size) throw new Error('存储文件大小不匹配');
      const etag = `"${sha}"`;
      const headers = { 'content-type': 'application/octet-stream', 'content-length': size, 'accept-ranges': 'bytes', etag,
        'cache-control': 'private, no-store', 'x-content-type-options': 'nosniff' };
      let range;
      if (req.method === 'GET' && req.headers.range != null && (req.headers['if-range'] == null || req.headers['if-range'] === etag)) {
        range = parseRange(req.headers.range, size);
        if (!range) {
          res.writeHead(416, { ...headers, 'content-range': `bytes */${size}`, 'content-length': 0 });
          res.end();
          return 416;
        }
        headers['content-range'] = `bytes ${range.start}-${range.end}/${size}`;
        headers['content-length'] = range.end - range.start + 1;
      }
      const status = range ? 206 : 200;
      res.writeHead(status, headers);
      if (req.method === 'HEAD') res.end();
      else await pipeline(handle.createReadStream({ ...range, autoClose: false }), res);
      return status;
    } finally {
      await handle.close();
    }
  }

  // 路径由不可变摘要定位。磁盘检查在账号写锁外完成，提交时重新验证账号所有权，防止并发回收。
  async function inspectBlobs(account, shaList) {
    const missing = new Set();
    if (!shaList.length) return missing;
    const { rows } = await pool.query(
      'SELECT sha256, size FROM library_blobs WHERE account_id=$1 AND sha256=ANY($2::text[])', [account, shaList]);
    await mapLimited(rows, files.limit, async ({ sha256: sha, size }) => files.run(account, async () => {
      const info = await lstat(blobPath(account, sha)).catch((e) => { if (e.code === 'ENOENT') return null; throw e; });
      if (!info?.isFile() || info.size !== size) missing.add(sha);
    }));
    return missing;
  }

  async function commitFiles(tx, account, op, shaList, missing, rows) {
    const { library_id: id, upserts, deletes } = op;
    if (shaList.length) {
      const owned = await tx.query('SELECT sha256, size FROM library_blobs WHERE account_id=$1 AND sha256=ANY($2::text[])', [account, shaList]);
      const sizes = new Map(owned.rows.map((r) => [r.sha256, r.size]));
      for (const sha of shaList) if (!sizes.has(sha)) missing.add(sha);
      if (missing.size) throw new LibraryError('请先上传清单所需文件', 409, 'missing_blob', { missing: [...missing] });
      if (upserts.some((f) => sizes.get(f.sha256) !== f.size)) {
        throw new LibraryError('清单大小与已上传文件不一致', 422, 'size_mismatch');
      }
    }
    if (deletes.length || upserts.length) {
      // 先移除被修改的行，允许同一事务中交换文件路径。
      await tx.query('DELETE FROM library_files WHERE account_id=$1 AND library_id=$2 AND id=ANY($3::text[])',
        [account, id, [...deletes, ...upserts.map((f) => f.id)]]);
    }
    if (upserts.length) {
      const keys = upserts.map((f) => pathKey(f.path));
      // 按路径组件排序后父文件紧邻第一个子项，大批增量无需做两份清单的笛卡尔积。
      const conflict = await tx.query(`WITH paths AS (
          SELECT path_key FROM library_files WHERE account_id=$1 AND library_id=$2
          UNION ALL SELECT unnest($3::text[])
        ), neighbors AS (
          SELECT path_key, lag(path_key) OVER (ORDER BY string_to_array(path_key, '/') COLLATE "C") AS prev FROM paths
        ) SELECT 1 FROM neighbors WHERE path_key=prev OR starts_with(path_key, prev || '/') LIMIT 1`, [account, id, keys]);
      if (conflict.rowCount) throw new LibraryError('文件路径与现有文件或目录冲突', 409, 'path_conflict');
      await tx.query(`INSERT INTO library_files(account_id, library_id, id, path, path_key, sha256)
        SELECT $1,$2,u.id,u.path,u.path_key,u.sha256
        FROM jsonb_to_recordset($3::jsonb) AS u(id text, path text, path_key text, sha256 text)`,
      [account, id, rows]);
      await tx.query(`UPDATE library_blobs SET upload_pending=FALSE
        WHERE account_id=$1 AND sha256=ANY($2::text[]) AND upload_pending IS DISTINCT FROM FALSE`, [account, shaList]);
    }
  }

  async function operation(account, kind, input, fingerprints = null) {
    let prepared;
    if (kind === 'commit') {
      if (workers && (fingerprints || input?.upserts?.length > 256 || input?.deletes?.length > 256)) {
        try {
          prepared = await workers.run(account, { kind: 'manifest', input, staged: !!fingerprints });
        } catch (e) {
          if (e.status === 400 || e.status === 409) throw new LibraryError(e.message, e.status, e.code);
          throw e;
        }
      } else {
        prepared = prepareManifest(input, !!fingerprints);
      }
    }
    const op = prepared?.op ?? parseOperation(kind, input);
    const { op_id: opId, library_id: id, base_version: base } = op;
    const fingerprint = prepared?.fingerprint ?? digest(JSON.stringify({ kind, op }));
    const hashes = [...new Set(op.upserts?.map((f) => f.sha256))];
    const missing = await inspectBlobs(account, hashes);
    const saved = await withTx(pool, async (tx) => {
      await tx.query('SELECT 1 FROM accounts WHERE id=$1 FOR UPDATE', [account]);
      const prev = (await tx.query('SELECT fingerprint, result FROM library_ops WHERE account_id=$1 AND op_id=$2', [account, opId])).rows[0];
      if (prev) {
        if (prev.fingerprint !== fingerprint) throw new LibraryError('op_id 已用于不同操作', 409, 'op_id_reused');
        return { result: prev.result, changed: false };
      }
      const cur = (await tx.query('SELECT version, name, trashed_at, expires_at FROM libraries WHERE account_id=$1 AND library_id=$2', [account, id])).rows[0];
      const current = state(id, cur);
      if (current.version !== base) throw new LibraryError('知识库已在其他设备修改', 409, 'version_conflict', { current });
      if (kind !== 'commit' && !cur) throw new LibraryError('知识库不存在', 404, 'library_not_found');
      if ((kind === 'restore' && !current.deleted) || (kind !== 'restore' && cur && current.deleted)) {
        throw new LibraryError('知识库状态不允许该操作', 409, 'state_conflict', { current });
      }
      const t = now();
      if (kind === 'restore' && cur.expires_at.getTime() <= t.getTime()) {
        throw new LibraryError('知识库已超过 30 天恢复期限', 410, 'trash_expired', { current });
      }
      const row = {
        version: base + 1,
        name: kind === 'commit' ? op.name : cur.name,
        trashed_at: kind === 'trash' ? t : null,
        expires_at: kind === 'trash' ? new Date(t.getTime() + TRASH_MS) : null,
      };
      await tx.query(`INSERT INTO libraries(account_id, library_id, version, name, trashed_at, expires_at) VALUES ($1,$2,$3,$4,$5,$6)
        ON CONFLICT (account_id, library_id) DO UPDATE SET version=EXCLUDED.version, name=EXCLUDED.name,
        trashed_at=EXCLUDED.trashed_at, expires_at=EXCLUDED.expires_at`, [account, id, row.version, row.name, row.trashed_at, row.expires_at]);
      if (kind === 'commit') await commitFiles(tx, account, op, hashes, missing, prepared.rows);
      const seq = await nextSeq(tx, account);
      const result = { op_id: opId, ...state(id, row), seq };
      const change = { ...state(id, row), seq, base_version: base, kind, upserts: op.upserts ?? [], deletes: op.deletes ?? [] };
      await tx.query('INSERT INTO library_changes(account_id, seq, change) VALUES ($1,$2,$3)', [account, seq, JSON.stringify(change)]);
      await tx.query('INSERT INTO library_ops(account_id, op_id, fingerprint, result, stage_fingerprints) VALUES ($1,$2,$3,$4,$5)',
        [account, opId, fingerprint, JSON.stringify(result), fingerprints]);
      if (fingerprints) await tx.query('DELETE FROM library_staging WHERE account_id=$1 AND op_id=$2', [account, opId]);
      return { result, changed: true };
    });
    if (saved.changed) onChange(account);
    return saved.result;
  }

  function validateParts(input) {
    if (!isInt(input?.part_count) || !input.part_count || input.part_count > 64) {
      throw new LibraryError('片段总数应在 1 到 64 之间');
    }
  }

  const reused = () => new LibraryError('op_id 已用于不同操作', 409, 'op_id_reused');

  async function stage(account, input) {
    validateParts(input);
    const { part_count: count, part_index: index } = input;
    if (!isInt(index) || index >= count) throw new LibraryError('清单片段序号无效');
    const op = parseOperation('commit', input);
    const serialized = JSON.stringify(op);
    const fingerprint = digest(serialized);
    const ack = { op_id: op.op_id, part_index: index, part_count: count, staged: true };
    const previous = (await pool.query('SELECT stage_fingerprints FROM library_ops WHERE account_id=$1 AND op_id=$2',
      [account, op.op_id])).rows[0];
    if (previous) {
      if (previous.stage_fingerprints?.length !== count || previous.stage_fingerprints[index] !== fingerprint) throw reused();
      return ack;
    }
    const part = await pool.query(`INSERT INTO library_staging(account_id, op_id, part_index, part_count, fingerprint, payload)
      VALUES ($1,$2,$3,$4,$5,$6)
      ON CONFLICT (account_id,op_id,part_index) DO UPDATE SET updated_at=now()
      WHERE library_staging.fingerprint=EXCLUDED.fingerprint AND library_staging.part_count=EXCLUDED.part_count`,
    [account, op.op_id, index, count, fingerprint, serialized]);
    if (!part.rowCount) throw reused();
    return ack;
  }

  async function publish(account, input) {
    validateParts(input);
    const op = parseOperation('publish', input);
    const { part_count: count } = input;
    const { rows } = await pool.query(`SELECT part_index, part_count, payload, fingerprint FROM library_staging
      WHERE account_id=$1 AND op_id=$2 ORDER BY part_index`, [account, op.op_id]);
    if (rows.length !== count) {
      // 响应丢失重放或并发发布时，成功结果与删除暂存分片在同一个事务中可见。
      const previous = (await pool.query('SELECT result, stage_fingerprints FROM library_ops WHERE account_id=$1 AND op_id=$2',
        [account, op.op_id])).rows[0];
      if (previous) {
        if (previous.stage_fingerprints?.length !== count || previous.result.library_id !== op.library_id ||
            previous.result.version !== op.base_version + 1) throw reused();
        return previous.result;
      }
      throw new LibraryError('请重新上传完整的清单片段', 409, 'missing_parts');
    }
    const name = rows[0].payload.name;
    const merged = { ...op, name, upserts: [], deletes: [] };
    for (const [index, row] of rows.entries()) {
      const part = row.payload;
      if (row.part_index !== index || row.part_count !== count || part.library_id !== op.library_id ||
          part.base_version !== op.base_version || part.name !== name) throw reused();
      merged.upserts.push(...part.upserts);
      merged.deletes.push(...part.deletes);
    }
    return operation(account, 'commit', merged, rows.map((part) => part.fingerprint));
  }

  // 清理资格只来自到期清单，保留库的删除状态、版本及变更日志。
  async function collectExpiredTrash() {
    const cutoff = now();
    await pool.query("DELETE FROM library_staging WHERE updated_at < now() - interval '1 day'");
    const { rows: accounts } = await pool.query(`SELECT account_id FROM library_blob_gc
      UNION SELECT l.account_id FROM libraries l
      WHERE l.trashed_at IS NOT NULL AND l.expires_at <= $1 AND EXISTS (
        SELECT 1 FROM library_files f WHERE f.account_id=l.account_id AND f.library_id=l.library_id)
      ORDER BY account_id`, [cutoff]);
    const counts = { releasedFiles: 0, removedBlobs: 0 };
    const failures = [];
    await mapLimited(accounts, 2, ({ account_id: account }) => blobMaintenance.run(account, async () => {
      try {
        const releasedFiles = await withTx(pool, async (tx) => {
          await tx.query('SELECT 1 FROM accounts WHERE id=$1 FOR NO KEY UPDATE', [account]);
          const { rows: [released] } = await tx.query(`WITH batch AS (
            SELECT f.library_id, f.id FROM library_files f JOIN libraries l USING (account_id, library_id)
            WHERE f.account_id=$1 AND l.trashed_at IS NOT NULL AND l.expires_at <= $2
            ORDER BY f.library_id, f.id LIMIT $3
          ), released AS (
            DELETE FROM library_files f USING batch
            WHERE f.account_id=$1 AND f.library_id=batch.library_id AND f.id=batch.id RETURNING f.sha256
          ), queued AS (
            INSERT INTO library_blob_gc(account_id, sha256) SELECT DISTINCT $1, sha256 FROM released
            ON CONFLICT DO NOTHING
          ) SELECT count(*) AS count FROM released`, [account, cutoff, GC_BATCH_SIZE]);
          // 先提交所有权撤销，再碰磁盘；外键也会在文件还在时验证。
          await tx.query(`WITH eligible AS (
            SELECT q.sha256 FROM library_blob_gc q JOIN library_blobs b USING (account_id, sha256)
            WHERE q.account_id=$1 AND b.upload_pending IS FALSE
              AND NOT EXISTS (SELECT 1 FROM library_files f WHERE f.account_id=$1 AND f.sha256=q.sha256)
              AND NOT EXISTS (SELECT 1 FROM share_blob_pins p WHERE p.sender_id=$1 AND p.sha256=q.sha256)
            ORDER BY q.sha256 LIMIT $2
          ) DELETE FROM library_blobs b USING eligible e WHERE b.account_id=$1 AND b.sha256=e.sha256`,
          [account, GC_BATCH_SIZE]);
          return released.count;
        });
        counts.releasedFiles += releasedFiles;
        const { rows } = await pool.query(`SELECT q.sha256 FROM library_blob_gc q WHERE q.account_id=$1
            AND NOT EXISTS (SELECT 1 FROM library_blobs b WHERE b.account_id=$1 AND b.sha256=q.sha256)
            ORDER BY q.sha256 LIMIT $2`, [account, GC_BATCH_SIZE]);
        if (!rows.length) return;
        const dir = blobDir(account);
        if (!(await lstat(dir)).isDirectory()) throw new Error('知识库账号存储目录不可用');
        const removed = [];
        await mapLimited(rows, files.limit, ({ sha256: sha }) =>
          files.run(account, async () => {
            try {
              // 已打开的下载继续通过文件句柄读取；平台拒绝删除时保留队列下次重试。
              await unlink(blobPath(account, sha));
            } catch (e) {
              if (e.code !== 'ENOENT') {
                failures.push(e);
                return;
              }
            }
            removed.push(sha);
          }, { background: true }));
        // 账号目录不可用时保留队列，以便存储卷恢复后重试。
        if (!(await lstat(dir)).isDirectory()) throw new Error('知识库账号存储目录不可用');
        await pool.query('DELETE FROM library_blob_gc WHERE account_id=$1 AND sha256=ANY($2::text[])', [account, removed]);
        counts.removedBlobs += removed.length;
      } catch (e) {
        failures.push(e);
      }
    }, { background: true }));
    if (failures.length) throw new AggregateError(failures, `知识库回收清理失败：${failures[0].message}`);
    return counts;
  }

  async function pull(account, params) {
    const since = integerParam(params.get('since'), 0, 'since');
    const limit = integerParam(params.get('limit'), 25, 'limit');
    if (limit < 1 || limit > 100) throw new LibraryError('limit 应在 1 到 100 之间');
    // 同一语句快照读取账号头部与知识库日志；不把并发提交跳过去。
    const { rows } = await pool.query(`SELECT a.seq AS head, c.seq,
      CASE WHEN c.bytes_before <= 4194304 THEN c.change ELSE NULL END AS change FROM accounts a
      LEFT JOIN LATERAL (SELECT seq, change,
        COALESCE(sum(octet_length(change::text)) OVER (ORDER BY seq ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING), 0) AS bytes_before
        FROM (SELECT seq, change FROM library_changes WHERE account_id=a.id AND seq>$2 ORDER BY seq LIMIT $3) page) c ON true
      WHERE a.id=$1 ORDER BY c.seq`, [account, since, limit + 1]);
    const head = rows[0]?.head ?? 0;
    if (since > head) throw new LibraryError('游标超过账号当前版本', 400, 'invalid_cursor');
    const changes = rows.filter((r) => r.change != null).slice(0, limit).map((r) => r.change);
    const more = rows.at(-1)?.seq != null && rows.at(-1).seq !== changes.at(-1)?.seq;
    return { cursor: more ? changes.at(-1).seq : head, more, changes };
  }

  async function manifest(account, id) {
    if (!isId(id)) throw new LibraryError('library_id 无效');
    const { rows } = await pool.query(`SELECT l.version,l.name,l.trashed_at,l.expires_at,
      CASE WHEN l.trashed_at IS NULL THEN COALESCE((SELECT jsonb_agg(jsonb_build_object('id', f.id, 'path', f.path,
        'sha256', f.sha256, 'size', b.size) ORDER BY f.path_key) FROM library_files f
        JOIN library_blobs b USING (account_id, sha256) WHERE f.account_id=l.account_id AND f.library_id=l.library_id), '[]'::jsonb)
      ELSE '[]'::jsonb END AS files FROM libraries l WHERE l.account_id=$1 AND l.library_id=$2`, [account, id]);
    const row = rows[0];
    if (!row) throw new LibraryError('知识库不存在', 404, 'library_not_found');
    return { ...state(id, row), files: row.files };
  }

  return {
    operation, stage, publish, pull, manifest, collectExpiredTrash,
    async blob(req, res, pathname, account) {
      const sha = pathname.slice(BLOB_PREFIX.length);
      if (!isSha(sha)) throw new LibraryError('应提供 64 位小写 SHA-256');
      if (req.method === 'PUT') return { status: 200, body: await putBlob(req, account, sha) };
      if (req.method === 'GET' || req.method === 'HEAD') return { status: await sendBlob(req, res, account, sha) };
      res.setHeader('allow', 'PUT, HEAD, GET');
      throw new LibraryError('不支持的请求方法', 405, 'method_not_allowed');
    },
  };
}
