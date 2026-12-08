// 学习数据同步：提交操作（幂等、版本冲突、答题并发）与按游标增量拉取。
import { getRecord, withTx, writeRecord } from './db.mjs';
import { isLearningDayKey, readPauseIntervals } from './learning_day.mjs';
import { applyPostpone } from './postpone.mjs';

/** 与客户端 kSyncEntities 一致。 */
export const ENTITIES = new Set([
  'plan_version', 'plan_state', 'todo_state', 'acceptance', 'postpone', 'coding_session', 'code_submission',
  'algorithm_record', 'interview_record', 'study_time', 'deck', 'card', 'review_state', 'review_session',
  'review_log', 'card_batch',
]);

const KINDS = new Set(['upsert', 'delete', 'review']);
const MAX_OPS = 500;
const INSTANCE_ID = /^(?:instance|legacy)-[\w-]+$/;

// V1 更新已存在的学习记录时，不覆盖它不认识的归属字段。
const INSTANCE_FIELDS = new Map([
  ['todo_state', ['instance_id', 'task_id']], ['acceptance', ['instance_id']],
  ['coding_session', ['instance_id']], ['code_submission', ['instance_id']],
  ['algorithm_record', ['instance_id', 'task_id']], ['interview_record', ['instance_id', 'task_id']],
  ['study_time', ['instance_id', 'task_id']],
  ['card_batch', ['instance_id', 'route_version_id', 'route_revision', 'plan_state_version', 'instance_revision', 'task_id', 'carried_from']],
]);

export class SyncError extends Error {
  constructor(message, status = 400) {
    super(message);
    this.status = status;
  }
}

function stable(v) {
  if (Array.isArray(v)) return `[${v.map(stable).join(',')}]`;
  if (v && typeof v === 'object') {
    return `{${Object.keys(v).sort().map((k) => `${JSON.stringify(k)}:${stable(v[k])}`).join(',')}}`;
  }
  return JSON.stringify(v ?? null);
}

const sameData = (a, b) => stable(a) === stable(b);

function chainKey(op) {
  return op.kind === 'review' ? `review_state/${op.payload?.card_id}` : `${op.entity}/${op.record_id}`;
}

function validateOp(op) {
  if (!op || typeof op !== 'object') throw new SyncError('操作格式错误');
  if (typeof op.op_id !== 'string' || !op.op_id || op.op_id.length > 120) throw new SyncError('op_id 无效');
  if (!ENTITIES.has(op.entity)) throw new SyncError(`未知实体: ${op.entity}`);
  if (typeof op.record_id !== 'string' || !op.record_id || op.record_id.length > 200) throw new SyncError('record_id 无效');
  if (!KINDS.has(op.kind)) throw new SyncError(`未知操作类型: ${op.kind}`);
  if (op.kind === 'review' && (op.entity !== 'review_log' || typeof op.payload?.card_id !== 'string')) {
    throw new SyncError('答题操作格式错误');
  }
  if (op.payload != null && typeof op.payload !== 'object') throw new SyncError('payload 应为对象');
}

/**
 * 按顺序应用一批操作。每项操作单独一个事务：应用、登记幂等结果、推进账号游标。
 * 同一请求里对同一记录的连续操作可设 chain=true，以前一项操作得到的版本作为基础版本。
 * @returns {Promise<object[]>} 每项操作的结果
 */
export async function applyOps(pool, { accountId, deviceId, ops, now = () => new Date(), onChange }) {
  if (!Array.isArray(ops)) throw new SyncError('ops 应为数组');
  if (ops.length > MAX_OPS) throw new SyncError(`单次最多提交 ${MAX_OPS} 项操作`);
  ops.forEach(validateOp);
  const chain = new Map();
  const results = [];
  let changed = false;
  for (const op of ops) {
    const key = chainKey(op);
    let base = Number(op.base_version ?? 0);
    if (op.chain && chain.has(key)) {
      const prev = chain.get(key);
      if (prev === null) {
        results.push({ op_id: op.op_id, status: 'conflict', blocked: true, message: '前一项修改存在冲突，等待处理' });
        continue;
      }
      base = prev;
    }
    const r = await withTx(pool, async (c) => {
      await c.query('SELECT 1 FROM accounts WHERE id=$1 FOR UPDATE', [accountId]);
      const prev = await c.query('SELECT result FROM applied_ops WHERE account_id=$1 AND op_id=$2', [accountId, op.op_id]);
      if (prev.rowCount > 0) return { ...prev.rows[0].result, duplicate: true };
      let res;
      if (op.entity === 'postpone') {
        res = await applyPostpone(c, { accountId, deviceId, op, now: now() });
      } else if (op.kind === 'review') {
        res = await applyReview(c, { accountId, deviceId, op, base });
      } else {
        res = await applyGeneric(c, { accountId, deviceId, op, base });
      }
      res = { op_id: op.op_id, ...res };
      // 只登记改变了服务端状态或已被接受的结果；冲突和拒绝可在处理后用新操作重试。
      if (res.status === 'ok' || res.status === 'superseded') {
        await c.query('INSERT INTO applied_ops(account_id, op_id, result) VALUES ($1, $2, $3)', [
          accountId,
          op.op_id,
          JSON.stringify({ ...res, wrote: undefined }),
        ]);
      }
      return res;
    });
    if (r.wrote) changed = true;
    delete r.wrote;
    if (r.status === 'ok') chain.set(key, op.kind === 'review' ? r.state_version : r.version);
    else if (r.status === 'superseded') chain.set(key, r.records?.[0]?.version ?? null);
    else chain.set(key, null);
    results.push(r);
  }
  if (changed && onChange) onChange(accountId);
  return results;
}

async function applyGeneric(c, { accountId, deviceId, op, base }) {
  const cur = await getRecord(c, accountId, op.entity, op.record_id, { forUpdate: true });
  const curV = cur?.version ?? 0;
  const deleting = op.kind === 'delete';
  const data = deleting ? (cur?.data ?? null) : { ...op.payload };
  const current = { entity: op.entity, id: op.record_id, version: curV, deleted: cur?.deleted ?? true, data: cur?.data ?? null };
  const reject = (message) => ({ status: 'rejected', message, records: [current] });
  if (!deleting) {
    for (const field of INSTANCE_FIELDS.get(op.entity) ?? []) {
      if (data[field] == null && cur?.data?.[field] != null) data[field] = cur.data[field];
    }
    if (cur?.data?.instance_id && INSTANCE_FIELDS.has(op.entity) && data.instance_id !== cur.data.instance_id) {
      return reject('不能变更学习记录所属实例');
    }
    if (op.entity === 'plan_state') {
      if (op.record_id === 'current') {
        // 活跃资格只来自这个固定主键。保存内容与指针使用独立记录，允许离线基线分批到达。
        if (data.instance_id != null && (typeof data.instance_id !== 'string' || !INSTANCE_ID.test(data.instance_id) ||
            typeof data.version_id !== 'string' || !isLearningDayKey(data.start_day_key))) return reject('活跃路线指针无效');
      } else if (INSTANCE_ID.test(op.record_id)) {
        if (data.instance_id != null || typeof data.version_id !== 'string' || !isLearningDayKey(data.start_day_key) ||
            !readPauseIntervals(data.pauses_json)) return reject('学习实例数据无效');
        const previousVersion = cur?.data?.version_id;
        const initialLegacy = !previousVersion && op.record_id.startsWith('legacy-') && op.record_id !== `legacy-${data.version_id}`;
        if (initialLegacy || (previousVersion && previousVersion !== data.version_id && curV === base)) {
          const revision = await getRecord(c, accountId, 'plan_state', `revision-${op.record_id}-${data.version_id}`);
          if (!revision || revision.deleted || revision.data?.instance_id !== op.record_id ||
              revision.data.version_id !== data.version_id ||
              (previousVersion && revision.data.revision_from !== previousVersion)) return reject('学习实例缺少匹配的路线修订');
        }
      }
    }
  }
  if (curV !== base) {
    if (cur && cur.deleted === deleting && (deleting || sameData(cur.data, data))) {
      return { status: 'ok', version: curV };
    }
    return {
      status: 'conflict',
      message: '该记录已在其他设备修改',
      records: [current],
    };
  }
  if (deleting && (!cur || cur.deleted)) return { status: 'ok', version: curV };
  const w = await writeRecord(c, { accountId, entity: op.entity, recordId: op.record_id, data, deleted: deleting, deviceId });
  return { status: 'ok', version: w.version, wrote: true };
}

/**
 * 答题：复习历史总是保留；排程状态只由基于当前版本的答题推进。
 * 两台设备离线对同一排程版本答题时，先到的推进排程，后到的历史注明 schedule_applied=0。
 */
async function applyReview(c, { accountId, deviceId, op, base }) {
  const { state, ...log } = op.payload;
  const cardId = log.card_id;
  const stateCur = await getRecord(c, accountId, 'review_state', cardId, { forUpdate: true });
  const stateV = stateCur?.version ?? 0;
  const applied = stateV === base && state && typeof state === 'object';
  const logCur = await getRecord(c, accountId, 'review_log', op.record_id, { forUpdate: true });
  let logV = logCur?.version ?? 0;
  if (!logCur) {
    const w = await writeRecord(c, {
      accountId,
      entity: 'review_log',
      recordId: op.record_id,
      data: { ...log, schedule_applied: applied ? 1 : 0 },
      deviceId,
    });
    logV = w.version;
  }
  if (applied) {
    const w = await writeRecord(c, { accountId, entity: 'review_state', recordId: cardId, data: state, deviceId });
    return { status: 'ok', version: logV, state_version: w.version, wrote: true };
  }
  return {
    status: 'superseded',
    version: logV,
    message: '其他设备已先提交该卡片的答题，本次记录保留在历史中，排程以先到的结果为准',
    records: [
      { entity: 'review_state', id: cardId, version: stateV, deleted: stateCur ? stateCur.deleted : true, data: stateCur?.data ?? null },
      { entity: 'review_log', id: op.record_id, version: logV, deleted: false, data: { ...log, schedule_applied: 0 } },
    ],
    wrote: !logCur,
  };
}

/** 增量拉取：返回游标之后每条记录的最新版本，按提交顺序。 */
export async function pullChanges(pool, { accountId, since = 0, limit = 500 }) {
  const lim = Math.max(1, Math.min(1000, Number(limit) || 500));
  const r = await pool.query(
    `SELECT entity, record_id, data, version, deleted, seq FROM records
     WHERE account_id=$1 AND seq > $2 ORDER BY seq LIMIT $3`,
    [accountId, Number(since) || 0, lim + 1],
  );
  const rows = r.rows.slice(0, lim);
  const acc = await pool.query('SELECT seq FROM accounts WHERE id=$1', [accountId]);
  return {
    changes: rows.map((x) => ({ entity: x.entity, id: x.record_id, version: x.version, deleted: x.deleted, data: x.data, seq: x.seq })),
    cursor: rows.length ? rows[rows.length - 1].seq : Number(since) || 0,
    more: r.rows.length > lim,
    head: acc.rows[0]?.seq ?? 0,
  };
}
