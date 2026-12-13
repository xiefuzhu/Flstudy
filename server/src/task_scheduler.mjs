// 轮转账号，按任务实际占用的槽位限流。耗尽等待上限时立即返回，防止堆积文件和请求体。
export class BusyError extends Error {
  constructor() {
    super('任务队列繁忙，请稍后重试');
    this.code = 'queue_full';
    this.status = 503;
  }
}

export class AccountScheduler {
  constructor(limit, perAccount = limit, maxQueued = Math.max(128, limit * 16)) {
    this.limit = limit;
    this.perAccount = Math.min(limit, perAccount);
    this.maxQueued = maxQueued;
    this.running = 0;
    this.interactiveRun = 0;
    this.queued = 0;
    this.queues = new Map();
    this.active = new Map();
  }

  stats() {
    return { limit: this.limit, running: this.running, queued: this.queued };
  }

  run(account, task, { background = false } = {}) {
    if (this.queued >= this.maxQueued) return Promise.reject(new BusyError());
    return new Promise((resolve, reject) => {
      const queue = this.queues.get(account) ?? [];
      const index = background ? -1 : queue.findIndex((job) => job.background);
      queue.splice(index < 0 ? queue.length : index, 0, { task, resolve, reject, background });
      this.queues.set(account, queue);
      this.queued++;
      this.drain();
    });
  }

  drain() {
    while (this.running < this.limit && this.queued > 0) {
      let selected;
      const serveBackground = this.interactiveRun >= 8;
      for (const [account, queue] of this.queues) {
        if ((this.active.get(account) ?? 0) >= this.perAccount) continue;
        selected ??= account;
        if (serveBackground ? queue.at(-1).background : !queue[0].background) {
          selected = account;
          break;
        }
      }
      if (selected === undefined) return;
      const queue = this.queues.get(selected);
      this.queues.delete(selected);
      const index = serveBackground ? queue.findIndex((job) => job.background) : -1;
      const [job] = queue.splice(Math.max(index, 0), 1);
      this.interactiveRun = job.background ? 0 : this.interactiveRun + 1;
      if (queue.length) this.queues.set(selected, queue);
      this.queued--;
      this.running++;
      this.active.set(selected, (this.active.get(selected) ?? 0) + 1);
      Promise.resolve().then(job.task).then(job.resolve, job.reject).finally(() => {
        this.running--;
        const count = this.active.get(selected) - 1;
        if (count) this.active.set(selected, count);
        else this.active.delete(selected);
        this.drain();
      });
    }
  }
}

// 单进程内按账号协调上传的最终链接、接收分享与垃圾回收，磁盘操作期间不阻塞学习写入。
export const blobMaintenance = new AccountScheduler(8, 1);

// 每次只创建 limit 条执行链，失败后等待在途工作完成再交还调用者。
export async function mapLimited(items, limit, task) {
  const results = new Array(items.length);
  let next = 0;
  let failure;
  const consume = async () => {
    while (!failure && next < items.length) {
      const index = next++;
      try {
        results[index] = await task(items[index], index);
      } catch (error) {
        failure = error;
      }
    }
  };
  await Promise.all(Array.from({ length: Math.min(items.length, limit) }, consume));
  if (failure) throw failure;
  return results;
}
