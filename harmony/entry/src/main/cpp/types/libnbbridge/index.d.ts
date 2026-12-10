/**
 * Go 核心 (libnetbird.so) 的 NAPI 桥。
 * 所有方法参数与返回值都是 JSON 字符串，返回结构：{ ok: boolean, result?: any, error?: string }
 */

/** 加载 Go 核心，返回空串表示成功，否则为 dlopen 错误信息 */
export const loadCore: () => string;

/** 同步调用（只用于很快返回、不做网络 IO 的方法） */
export const call: (method: string, args: string) => string;

/** 在工作线程上调用（可阻塞，例如登录、联系服务器） */
export const callAsync: (method: string, args: string) => Promise<string>;

/**
 * 注册 Go -> ArkTS 回调。id == 0 为事件；id > 0 为请求，处理完必须调用 reply(id, ...)。
 * 返回空串表示成功。
 */
export const setHandler: (cb: (id: number, method: string, payload: string) => void) => string;

/** 回复 Go 发出的请求 */
export const reply: (id: number, result: string, isError: boolean) => void;
