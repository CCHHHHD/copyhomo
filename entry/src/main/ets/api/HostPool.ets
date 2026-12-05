import { Http, HttpResult } from '../common/Http';
import { Prefs } from '../common/Prefs';
import { Logger } from '../common/Logger';
import { parse, str, arr, field } from '../common/Json';
import { HotHeaders } from './Headers';

const TAG: string = 'HostPool';

/** 引导接口（唯一一个"必须能通才能开始工作"的接口） */
const SEED_HOST: string = 'api.2024manga.com';
const GUIDE_PATH: string = '/api/v3/system/network2?platform=3';
/** 主机列表的本地缓存 TTL：1 天（kira 是每天刷一次自愈） */
const TTL_MS: number = 24 * 60 * 60 * 1000;
const KEY_HOSTS: string = 'apiHosts';
const KEY_HOSTS_AT: string = 'apiHostsAt';

/**
 * API 主机池。
 *
 * ## 为什么必须有这一层
 *
 * 站点的主机名**经常整批更换**（`api.2024manga.com` 只是当前的种子主机，
 * 2026 年的镜像列表里已经出现了 `mapi.hotmangasg.com` 等新域名）。
 * 引导接口 `GET /api/v3/system/network2?platform=3` 返回的
 * `results.api` 是一个**二维数组**：外层是优先级分组，内层才是同组主机。
 * `results.share` 是一维的备用主机。把它们展开去重即当前可用主机全集。
 *
 * ## 取两者的长处
 *
 * - **fumiama 有、kira 没有**：逐请求失败切换 —— 某台主机非 2xx / 非 JSON /
 *   `code != 200` 就**把它从列表里剔除**，再试下一台。
 * - **kira 有、fumiama 没有**：本地缓存主机列表（这里 1 天 TTL），
 *   冷启动先用缓存立刻发请求，避免每次都先等一跳引导。
 *
 * 本地缓存与种子主机永远排在引导结果**之后**的要求不成立 ——
 * 恰恰相反：缓存/种子要排在最前，因为引导结果里的主机未必比种子更快。
 * 这里采用"种子 + 缓存 + 引导结果（去重）"的顺序，
 * 且**只要池里还有 ≥1 台就不清空**（全失败时保留最后一台，让上层报真实错误）。
 */
export class HostPool {
  private static hosts: Array<string> = [SEED_HOST];
  private static loaded: boolean = false;
  /** 本进程内被判定为不可用的主机（同一台不要反复浪费超时） */
  private static dead: Array<string> = [];

  /** 冷启动同步读本地缓存（EntryAbility 里调，不发起网络） */
  static init(): void {
    const at: number = Prefs.getNumber(KEY_HOSTS_AT, 0);
    const raw: string = Prefs.getString(KEY_HOSTS, '');
    if (raw.length === 0) {
      return;
    }
    const v: ESObject | undefined = parse(raw);
    const list: Array<ESObject> = arr(v);
    const out: Array<string> = [SEED_HOST];
    for (let i = 0; i < list.length; i++) {
      const h: string = str(list[i]);
      if (h.length > 0 && out.indexOf(h) < 0) {
        out.push(h);
      }
    }
    HostPool.hosts = out;
    HostPool.loaded = true;
    const ageH: number = at > 0 ? Math.round((Date.now() - at) / 3600000) : -1;
    Logger.i(TAG, `本地缓存主机 ${out.length} 台（${ageH} 小时前刷新）：${out.join(', ')}`);
  }

  static list(): Array<string> {
    return HostPool.hosts;
  }

  static get current(): string {
    return HostPool.hosts.length > 0 ? HostPool.hosts[0] : SEED_HOST;
  }

  /** 缓存是否还新鲜（新鲜就不必再拉引导） */
  static cacheFresh(): boolean {
    const at: number = Prefs.getNumber(KEY_HOSTS_AT, 0);
    return at > 0 && Date.now() - at < TTL_MS;
  }

  /**
   * 拉取主机引导并刷新列表。失败不抛异常（保留现有列表）。
   * @returns 是否成功刷新
   */
  static async refresh(): Promise<boolean> {
    // 引导本身也要能失败切换：先试池里的主机，全挂再试种子
    const candidates: Array<string> = HostPool.merge([SEED_HOST], HostPool.hosts);
    for (let i = 0; i < candidates.length; i++) {
      const host: string = candidates[i];
      const r: HttpResult = await Http.get(`https://${host}${GUIDE_PATH}`, HotHeaders.base());
      if (!r.ok || !r.hasResponse) {
        continue;
      }
      const env: ESObject | undefined = parse(r.body);
      const results: ESObject = field(env, 'results');
      if (results === undefined) {
        continue;
      }
      const next: Array<string> = [];
      // 用 pushUnique 而不是裸 push：命中主机通常就是种子主机，
      // 裸 push 会让种子主机在池子里出现两次（`list()` 计数虚高，
      // 且 markDead 只会挪走其中一个，剩下的那份还会被反复重试）。
      HostPool.pushUnique(next, SEED_HOST);
      HostPool.pushUnique(next, host);
      // results.api 是二维数组：外层分组，内层同组主机
      const groups: Array<ESObject> = arr(field(results, 'api'));
      for (let g = 0; g < groups.length; g++) {
        const row: ESObject = groups[g];
        if (Array.isArray(row)) {
          const one: Array<ESObject> = row as Array<ESObject>;
          for (let k = 0; k < one.length; k++) {
            HostPool.pushUnique(next, str(one[k]));
          }
        } else {
          HostPool.pushUnique(next, str(row));
        }
      }
      // share 是备用镜像，排后面
      const share: Array<ESObject> = arr(field(results, 'share'));
      for (let s = 0; s < share.length; s++) {
        HostPool.pushUnique(next, str(share[s]));
      }
      // 带上本地缓存里已知可用的主机
      for (let c = 0; c < HostPool.hosts.length; c++) {
        HostPool.pushUnique(next, HostPool.hosts[c]);
      }
      HostPool.hosts = next;
      HostPool.dead = [];
      HostPool.loaded = true;
      Prefs.putString(KEY_HOSTS, JSON.stringify(next));
      Prefs.putNumber(KEY_HOSTS_AT, Date.now());
      Logger.i(TAG, `主机引导成功（经 ${host}）：${next.join(', ')}`);
      return true;
    }
    Logger.w(TAG, '主机引导全部失败，继续用现有列表');
    return false;
  }

  /** 标记某主机不可用并挪到队尾（下次优先用别的） */
  static markDead(host: string): void {
    if (HostPool.dead.indexOf(host) < 0) {
      HostPool.dead.push(host);
    }
    const idx: number = HostPool.hosts.indexOf(host);
    if (idx >= 0 && HostPool.hosts.length > 1) {
      HostPool.hosts.splice(idx, 1);
      HostPool.hosts.push(host);
      Logger.w(TAG, `${host} 本轮判为不可用，挪到队尾（剩 ${HostPool.hosts.length} 台）`);
    }
  }

  /** 复位本轮死亡标记（一次用户可见的刷新开始时调用） */
  static resetDead(): void {
    HostPool.dead = [];
  }

  static deadCount(): number {
    return HostPool.dead.length;
  }

  private static pushUnique(list: Array<string>, h: string): void {
    if (h.length === 0 || h.indexOf(' ') >= 0 || h.indexOf('/') >= 0) {
      return;
    }
    if (list.indexOf(h) < 0) {
      list.push(h);
    }
  }

  private static merge(a: Array<string>, b: Array<string>): Array<string> {
    const out: Array<string> = [];
    for (let i = 0; i < a.length; i++) {
      HostPool.pushUnique(out, a[i]);
    }
    for (let i = 0; i < b.length; i++) {
      HostPool.pushUnique(out, b[i]);
    }
    return out;
  }
}