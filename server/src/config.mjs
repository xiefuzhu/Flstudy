// 服务配置：全部来自环境变量，模型密钥与数据库密码只通过部署环境注入。
import { fileURLToPath } from 'node:url';

function int(name, def) {
  const v = process.env[name];
  if (v == null || v === '') return def;
  const n = Number.parseInt(v, 10);
  if (!Number.isFinite(n)) throw new Error(`环境变量 ${name} 应为整数`);
  return n;
}

export function loadConfig(env = process.env) {
  const rawBlobLimit = env.LIBRARY_MAX_BLOB_BYTES || '536870912';
  const libraryMaxBlobBytes = Number(rawBlobLimit);
  if (!/^\d+$/u.test(rawBlobLimit) || !Number.isSafeInteger(libraryMaxBlobBytes) || libraryMaxBlobBytes <= 0) {
    throw new Error('LIBRARY_MAX_BLOB_BYTES 应为正整数');
  }
  return {
    port: int('PORT', 8787),
    host: env.HOST || '0.0.0.0',
    databaseUrl: env.DATABASE_URL || 'postgres://learning:learning@localhost:5432/learning',
    /** openai：OpenAI 兼容接口；mock：内置模拟模型（开发和测试用）。 */
    modelProvider: env.MODEL_PROVIDER || 'mock',
    modelBaseUrl: (env.MODEL_BASE_URL || 'https://api.openai.com/v1').replace(/\/+$/, ''),
    modelApiKey: env.MODEL_API_KEY || '',
    modelName: env.MODEL_NAME || 'gpt-4o-mini',
    modelTimeoutMs: int('MODEL_TIMEOUT_MS', 60000),
    modelRetries: int('MODEL_RETRIES', 2),
    pairCodeTtlMinutes: int('PAIR_CODE_TTL_MINUTES', 10),
    /** 每日出卡检查间隔；04:00 换日后的第一次检查为两个账号预生成当天新卡。 */
    dailyCheckIntervalMs: int('DAILY_CHECK_INTERVAL_MS', 60000),
    sseHeartbeatMs: int('SSE_HEARTBEAT_MS', 25000),
    maxBodyBytes: int('MAX_BODY_BYTES', 2 * 1024 * 1024),
    libraryDir: env.LIBRARY_STORAGE_DIR || fileURLToPath(new URL('../data/library/', import.meta.url)),
    libraryMaxBlobBytes,
  };
}
