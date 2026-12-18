/**
 * `libp0jsvm.so` 的 TypeScript 声明。
 *
 * 手写而非依赖 hvigor 自动生成，原因：自动生成的声明在增量构建时容易缺，
 * 手写一份能让 IDE 与编译器都稳定通过。
 * 函数签名与 cpp/napi_init.cpp 里的 napi_property_descriptor 一一对应。
 */
declare namespace p0jsvm {
  /** 执行完整 JSVM 探针，返回 `key=value` 形式的逐行报告。同步阻塞。 */
  function runProbe(): string;

  /**
   * 在常驻 VM 里执行一段 JS 源码，返回结果字符串。
   * 失败时返回 `__ERR__:<原因>`，不会抛异常。
   */
  function evalScript(source: string): string;

  /** 销毁常驻 VM，释放引擎资源。 */
  function destroyVm(): void;

  /**
   * 注册同步 HTTP 处理器。JS 侧调用 `hostSyncHttp(url)` 时会同步回调到这里，
   * 因此 handler 必须是同步函数、且必须返回字符串。
   */
  function setHttpHandler(handler: (url: string) => string): void;
}

export default p0jsvm;
