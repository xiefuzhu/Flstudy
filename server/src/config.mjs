// 服务配置：全部来自环境变量，模型密钥与数据库密码只通过部署环境注入。
import { fileURLToPath } from 'node:url';

export function loadConfig(env = process.env) {
  function int(name, def, min = 1, max = 2147483647) {
    const value = env[name];
    if (value == null || value === '') return def;
    const n = Number(value);
    if (!/^\d+$/u.test(value) || !Number.isSafeInteger(n) || n < min || n > max) {
      throw new Error(`环境变量 ${name} 应为 ${min} 至 ${max} 的整数`);
    }
    return n;
  }
  const rawBlobLimit = env.LIBRARY_MAX_BLOB_BYTES || '536870912';
  const libraryMaxBlobBytes = Number(rawBlobLimit);
  if (!/^\d+$/u.test(rawBlobLimit) || !Number.isSafeInteger(libraryMaxBlobBytes) || libraryMaxBlobBytes <= 0) {
    throw new Error('LIBRARY_MAX_BLOB_BYTES 应为正整数');
  }
  return {
    port: int('PORT', 8787, 0, 65535),
    workerThreads: int('WORKER_THREADS', 4, 1, 64),
    dbPoolMax: int('DB_POOL_MAX', 16, 1, 512),
    dailyCardConcurrency: int('DAILY_CARD_CONCURRENCY', 3, 1, 128),
    aiConcurrency: int('AI_CONCURRENCY', 6, 1, 512),
    aiPerAccount: int('AI_PER_ACCOUNT', 2, 1, 512),
    blobTransferConcurrency: int('BLOB_TRANSFER_CONCURRENCY', 24, 1, 512),
    blobPerAccount: int('BLOB_PER_ACCOUNT', 8, 1, 512),
    fileCheckConcurrency: int('FILE_CHECK_CONCURRENCY', 8, 1, 256),
    host: env.HOST || '0.0.0.0',
    databaseUrl: env.DATABASE_URL || 'postgres://learning:learning@localhost:5432/learning',
    /** openai：OpenAI 兼容接口；mock：内置模拟模型（开发和测试用）。 */
    modelProvider: env.MODEL_PROVIDER || 'mock',
    modelBaseUrl: (env.MODEL_BASE_URL || 'https://api.openai.com/v1').replace(/\/+$/, ''),
    modelApiKey: env.MODEL_API_KEY || '',
    modelName: env.MODEL_NAME || 'gpt-4o-mini',
    modelTimeoutMs: int('MODEL_TIMEOUT_MS', 60000),
    modelRetries: int('MODEL_RETRIES', 2, 0, 16),
    pairCodeTtlMinutes: int('PAIR_CODE_TTL_MINUTES', 10),
    /** 是否启用云端每日自动生成闪卡（默认关闭，仅在 AUTO_DAILY_CARDS=true/1 时开启）。 */
    autoDailyCards: env.AUTO_DAILY_CARDS === 'true' || env.AUTO_DAILY_CARDS === '1',
    /** 每日出卡检查间隔，04:00 换日后为各账号预生成当天新卡。 */
    dailyCheckIntervalMs: int('DAILY_CHECK_INTERVAL_MS', 60000),
    sseHeartbeatMs: int('SSE_HEARTBEAT_MS', 25000),
    maxBodyBytes: int('MAX_BODY_BYTES', 2 * 1024 * 1024),
    libraryDir: env.LIBRARY_STORAGE_DIR || fileURLToPath(new URL('../data/library/', import.meta.url)),
    libraryMaxBlobBytes,
  };
}
