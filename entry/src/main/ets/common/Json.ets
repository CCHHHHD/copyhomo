/**
 * ArkTS 里从 `JSON.parse` 出来的东西是 `ESObject`（结构化但无类型），
 * 直接当收窄工具用：字段缺失 / 类型不符时**一律回落到默认值**，
 * 而不是让 `undefined` 一路渗到 UI 里变成 `NaN` 或空字符串拼接。
 *
 * 这些函数在解析第三方响应时是安全网的一部分：
 * 站点字段随时可能缺失，解析函数必须永不抛异常。
 */

export function str(v: ESObject, def: string = ''): string {
  if (v === undefined || v === null) {
    return def;
  }
  if (typeof v === 'string') {
    return v as string;
  }
  if (typeof v === 'number' || typeof v === 'boolean') {
    return String(v);
  }
  return def;
}

export function num(v: ESObject, def: number = 0): number {
  if (v === undefined || v === null) {
    return def;
  }
  if (typeof v === 'number') {
    const n: number = v as number;
    return isFinite(n) ? n : def;
  }
  if (typeof v === 'string') {
    const n: number = Number.parseFloat(v as string);
    return isFinite(n) ? n : def;
  }
  return def;
}

export function int(v: ESObject, def: number = 0): number {
  const n: number = num(v, def);
  return Math.trunc(n);
}

export function bool(v: ESObject, def: boolean = false): boolean {
  if (v === undefined || v === null) {
    return def;
  }
  if (typeof v === 'boolean') {
    return v as boolean;
  }
  if (typeof v === 'number') {
    return (v as number) !== 0;
  }
  if (typeof v === 'string') {
    const s: string = (v as string).toLowerCase();
    return s === 'true' || s === '1';
  }
  return def;
}

/** 取对象字段；不是对象时返回 undefined */
export function obj(v: ESObject): ESObject | undefined {
  if (v === undefined || v === null) {
    return undefined;
  }
  if (typeof v === 'object') {
    return v;
  }
  return undefined;
}

/** 取数组；不是数组时返回空数组（调用方不必再判空） */
export function arr(v: ESObject): Array<ESObject> {
  if (v === undefined || v === null) {
    return [];
  }
  if (Array.isArray(v)) {
    return v as Array<ESObject>;
  }
  return [];
}

/** 对象字段取值（键不存在或父级不是对象 → undefined），省掉调用方的逐层判空 */
export function field(v: ESObject, key: string): ESObject {
  const o: ESObject | undefined = obj(v);
  if (o === undefined) {
    return undefined;
  }
  return (o as Record<string, ESObject>)[key];
}

/** `field(...)` 的链式版本：`path(o, 'comic.cover')` */
export function path(v: ESObject, dotted: string): ESObject {
  const parts: string[] = dotted.split('.');
  let cur: ESObject = v;
  for (let i = 0; i < parts.length; i++) {
    cur = field(cur, parts[i]);
    if (cur === undefined || cur === null) {
      return undefined;
    }
  }
  return cur;
}

/** 解析 JSON 文本；失败返回 undefined 并把片段交给调用方记日志 */
export function parse(text: string): ESObject | undefined {
  if (text === undefined || text === null || text.length === 0) {
    return undefined;
  }
  // 站点偶发返回字符串 "null"（空响应体被读成文本）—— 它是个合法的 JSON 值，
  // 但对我们是"没有数据"，必须显式挡掉，否则 `?? ''` 那一层根本兜不住。
  const t: string = text.trim();
  if (t === 'null' || t === 'undefined') {
    return undefined;
  }
  try {
    return JSON.parse(t) as ESObject;
  } catch (err) {
    return undefined;
  }
}