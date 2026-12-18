/*
 * P0 · JSVM 最小验证
 *
 * 只回答三个问题（Gate 1）：
 *   Q1  V8 能不能在应用进程里跑起来、跑任意 JS
 *   Q2  JS 能不能**同步**调用原生（这是书源 java.ajax() 的前提）
 *   Q3  V8 的正则能力是否明显强于 ArkTS（正则下沉的依据）
 *
 * 刻意不做的：异常恢复、多 VM、内存管理、模块加载器。
 * 这些是 P1 的事，P0 只要「能 / 不能」的结论。
 */

#include <napi/native_api.h>
#include <ark_runtime/jsvm.h>
#include <hilog/log.h>

#include <cstring>
#include <string>
#include <vector>

#define P0_DOMAIN 0x0F0F
#define P0_TAG "P0JSVM"
#define LOGI(...) OH_LOG_Print(LOG_APP, LOG_INFO, P0_DOMAIN, P0_TAG, __VA_ARGS__)

namespace {

std::string gReport;

void Line(const std::string& s) {
    gReport += s;
    gReport += "\n";
    LOGI("%{public}s", s.c_str());
}

const char* StatusName(JSVM_Status st) {
    switch (st) {
        case JSVM_OK: return "OK";
        case JSVM_INVALID_ARG: return "INVALID_ARG";
        case JSVM_OBJECT_EXPECTED: return "OBJECT_EXPECTED";
        case JSVM_STRING_EXPECTED: return "STRING_EXPECTED";
        case JSVM_NAME_EXPECTED: return "NAME_EXPECTED";
        case JSVM_FUNCTION_EXPECTED: return "FUNCTION_EXPECTED";
        case JSVM_NUMBER_EXPECTED: return "NUMBER_EXPECTED";
        case JSVM_BOOLEAN_EXPECTED: return "BOOLEAN_EXPECTED";
        case JSVM_ARRAY_EXPECTED: return "ARRAY_EXPECTED";
        case JSVM_GENERIC_FAILURE: return "GENERIC_FAILURE";
        case JSVM_PENDING_EXCEPTION: return "PENDING_EXCEPTION";
        case JSVM_CANCELLED: return "CANCELLED";
        case JSVM_ESCAPE_CALLED_TWICE: return "ESCAPE_CALLED_TWICE";
        case JSVM_HANDLE_SCOPE_MISMATCH: return "HANDLE_SCOPE_MISMATCH";
        default: return "OTHER";
    }
}

// 把 JS 值转成 UTF-8 字符串。非字符串值返回类型标记，避免误判。
std::string ToStr(JSVM_Env env, JSVM_Value v) {
    if (v == nullptr) {
        return "<null>";
    }
    size_t len = 0;
    if (OH_JSVM_GetValueStringUtf8(env, v, nullptr, 0, &len) != JSVM_OK) {
        return "<not-string>";
    }
    std::vector<char> buf(len + 1, 0);
    if (OH_JSVM_GetValueStringUtf8(env, v, buf.data(), len + 1, &len) != JSVM_OK) {
        return "<convert-failed>";
    }
    return std::string(buf.data(), len);
}

std::string TakeException(JSVM_Env env) {
    JSVM_Value ex = nullptr;
    if (OH_JSVM_GetAndClearLastException(env, &ex) != JSVM_OK || ex == nullptr) {
        return "<unknown>";
    }
    return ToStr(env, ex);
}

/*
 * 跑一段 JS，把结果按 name=value 记一行。
 * 每次调用自带 HandleScope，保证脚本产生的临时值不会泄漏到外层。
 */
bool Eval(JSVM_Env env, const std::string& name, const char* src) {
    JSVM_HandleScope hs = nullptr;
    if (OH_JSVM_OpenHandleScope(env, &hs) != JSVM_OK) {
        Line(name + "=OPEN_HANDLE_SCOPE_FAIL");
        return false;
    }

    JSVM_Value code = nullptr;
    if (OH_JSVM_CreateStringUtf8(env, src, strlen(src), &code) != JSVM_OK) {
        Line(name + "=CREATE_STRING_FAIL");
        OH_JSVM_CloseHandleScope(env, hs);
        return false;
    }

    JSVM_Script script = nullptr;
    JSVM_Status st = OH_JSVM_CompileScript(env, code, nullptr, 0, true, nullptr, &script);
    if (st != JSVM_OK) {
        Line(name + "=COMPILE_FAIL:" + std::string(StatusName(st)) + ":" + TakeException(env));
        OH_JSVM_CloseHandleScope(env, hs);
        return false;
    }

    JSVM_Value result = nullptr;
    st = OH_JSVM_RunScript(env, script, &result);
    if (st != JSVM_OK) {
        Line(name + "=RUN_FAIL:" + std::string(StatusName(st)) + ":" + TakeException(env));
        OH_JSVM_CloseHandleScope(env, hs);
        return false;
    }

    Line(name + "=" + ToStr(env, result));
    OH_JSVM_CloseHandleScope(env, hs);
    return true;
}

bool EvalBool(JSVM_Env env, const std::string& name, const char* expr) {
    // 把布尔表达式包成字符串，避免 ToStr 对 boolean 返回 <not-string>
    std::string wrapped = std::string("(") + expr + ")?'true':'false'";
    return Eval(env, name, wrapped.c_str());
}

/* ---------------- 注入给 JS 的原生函数 ---------------- */

// hostEcho(x) -> x  ：最简证明「JS 能调到 C++」
JSVM_Value HostEcho(JSVM_Env env, JSVM_CallbackInfo info) {
    size_t argc = 1;
    JSVM_Value args[1] = {nullptr};
    OH_JSVM_GetCbInfo(env, info, &argc, args, nullptr, nullptr);
    if (argc >= 1 && args[0] != nullptr) {
        return args[0];
    }
    JSVM_Value undef = nullptr;
    OH_JSVM_GetUndefined(env, &undef);
    return undef;
}

// hostAdd(a,b) -> a+b  ：证明参数与返回值都能双向转换
JSVM_Value HostAdd(JSVM_Env env, JSVM_CallbackInfo info) {
    size_t argc = 2;
    JSVM_Value args[2] = {nullptr, nullptr};
    OH_JSVM_GetCbInfo(env, info, &argc, args, nullptr, nullptr);
    int32_t a = 0;
    int32_t b = 0;
    if (argc >= 1 && args[0] != nullptr) {
        OH_JSVM_GetValueInt32(env, args[0], &a);
    }
    if (argc >= 2 && args[1] != nullptr) {
        OH_JSVM_GetValueInt32(env, args[1], &b);
    }
    JSVM_Value out = nullptr;
    OH_JSVM_CreateInt32(env, a + b, &out);
    return out;
}

// hostBlocking(ms) ：模拟「同步阻塞调用」（真实场景是用 requestSync 拉 HTML）
// 它证明的是：JS 执行到一半进入 C++，C++ 阻塞后返回，JS 继续跑 —— 同步语义成立。
JSVM_Value HostBlocking(JSVM_Env env, JSVM_CallbackInfo info) {
    size_t argc = 1;
    JSVM_Value args[1] = {nullptr};
    OH_JSVM_GetCbInfo(env, info, &argc, args, nullptr, nullptr);
    int32_t ms = 0;
    if (argc >= 1 && args[0] != nullptr) {
        OH_JSVM_GetValueInt32(env, args[0], &ms);
    }

    // 无第三方依赖的忙等，避免引入 <thread>/<chrono> 带来的额外链接需求
    volatile long long acc = 0;
    long long loops = static_cast<long long>(ms) * 300000LL;
    for (long long i = 0; i < loops; ++i) {
        acc += i;
    }

    JSVM_Value out = nullptr;
    OH_JSVM_CreateInt32(env, static_cast<int32_t>(ms), &out);
    return out;
}

// JSVM_Callback 是 JSVM_CallbackStruct*（结构体指针），不是函数指针。
// 必须自己包一层结构体；且结构体生命周期要覆盖 VM 存活期，所以放全局槽位。
typedef JSVM_Value (*HostFn)(JSVM_Env, JSVM_CallbackInfo);

JSVM_CallbackStruct gCbSlots[8];
int gCbUsed = 0;

bool BindFn(JSVM_Env env, JSVM_Value global, const char* name, HostFn fn) {
    if (gCbUsed >= static_cast<int>(sizeof(gCbSlots) / sizeof(gCbSlots[0]))) {
        return false;
    }
    JSVM_CallbackStruct* cs = &gCbSlots[gCbUsed++];
    cs->callback = fn;
    cs->data = nullptr;

    JSVM_Value f = nullptr;
    JSVM_Status st = OH_JSVM_CreateFunction(env, name, JSVM_AUTO_LENGTH, cs, &f);
    if (st != JSVM_OK) {
        return false;
    }
    return OH_JSVM_SetNamedProperty(env, global, name, f) == JSVM_OK;
}

/* ---------------- 跨层同步回调：JS → C++ → ArkTS ----------------
 *
 * 这是书源方案唯一没验证的一环。
 * hostBlocking 只证明了 JS 能进 C++；真实场景要再从 C++ 调回 ArkTS 的 requestSync。
 *
 * 两个运行时（JSVM 与 ArkTS NAPI）句柄不通用，只能拿字符串中转：
 *   JSVM_Value(string) → char* → napi_value(string) → ArkTS 函数
 *   → 返回 napi_value(string) → char* → JSVM_Value(string)
 */

napi_env gNapiEnv = nullptr;
napi_ref gHttpRef = nullptr;

// ArkTS 侧注册的同步 HTTP 处理器
napi_value SetHttpHandlerNapi(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    if (argc < 1 || args[0] == nullptr) {
        return nullptr;
    }
    if (gHttpRef != nullptr) {
        napi_delete_reference(env, gHttpRef);
        gHttpRef = nullptr;
    }
    if (napi_create_reference(env, args[0], 1, &gHttpRef) != napi_ok) {
        return nullptr;
    }
    gNapiEnv = env;
    LOGI("http handler registered");
    return nullptr;
}

// 注入给 JS 的 hostSyncHttp(url)：内部同步调用 ArkTS 处理器
JSVM_Value HostSyncHttp(JSVM_Env env, JSVM_CallbackInfo info) {
    size_t argc = 1;
    JSVM_Value args[1] = {nullptr};
    OH_JSVM_GetCbInfo(env, info, &argc, args, nullptr, nullptr);

    std::string url = (argc >= 1 && args[0] != nullptr) ? ToStr(env, args[0]) : "";
    std::string result = "__ERR__:no_handler";

    if (gNapiEnv != nullptr && gHttpRef != nullptr) {
        napi_value fn = nullptr;
        if (napi_get_reference_value(gNapiEnv, gHttpRef, &fn) == napi_ok && fn != nullptr) {
            napi_value jsUrl = nullptr;
            napi_create_string_utf8(gNapiEnv, url.c_str(), url.size(), &jsUrl);
            napi_value recv = nullptr;
            napi_get_undefined(gNapiEnv, &recv);
            napi_value ret = nullptr;
            napi_status st = napi_call_function(gNapiEnv, recv, fn, 1, &jsUrl, &ret);
            if (st != napi_ok) {
                result = "__ERR__:napi_call_status_" + std::to_string(static_cast<int>(st));
            } else if (ret == nullptr) {
                result = "__ERR__:null_return";
            } else {
                napi_valuetype vt = napi_undefined;
                napi_typeof(gNapiEnv, ret, &vt);
                if (vt != napi_string) {
                    result = "__ERR__:not_string_type_" + std::to_string(static_cast<int>(vt));
                } else {
                    size_t len = 0;
                    if (napi_get_value_string_utf8(gNapiEnv, ret, nullptr, 0, &len) == napi_ok) {
                        std::vector<char> buf(len + 1, 0);
                        if (napi_get_value_string_utf8(gNapiEnv, ret, buf.data(), len + 1, &len) == napi_ok) {
                            result = std::string(buf.data(), len);
                        }
                    }
                }
            }
        } else {
            result = "__ERR__:handler_gone";
        }
    }

    JSVM_Value out = nullptr;
    OH_JSVM_CreateStringUtf8(env, result.c_str(), result.size(), &out);
    return out;
}

bool RegisterNatives(JSVM_Env env) {
    JSVM_HandleScope hs = nullptr;
    if (OH_JSVM_OpenHandleScope(env, &hs) != JSVM_OK) {
        return false;
    }
    JSVM_Value global = nullptr;
    bool ok = false;
    if (OH_JSVM_GetGlobal(env, &global) == JSVM_OK && global != nullptr) {
        bool a = BindFn(env, global, "hostEcho", HostEcho);
        bool b = BindFn(env, global, "hostAdd", HostAdd);
        bool c = BindFn(env, global, "hostBlocking", HostBlocking);
        ok = a && b && c;
        Line(std::string("bindNatives=") + (ok ? "ok" : "partial"));
    }
    OH_JSVM_CloseHandleScope(env, hs);
    return ok;
}

/* ---------------- 测试用例 ---------------- */

void RunFeatureTests(JSVM_Env env) {
    Line("--- Q1 基础执行 ---");
    Eval(env, "q1.arith",
         "(function(){var s=0;for(var i=0;i<200000;i++){s=(s+i)%1000000007;}return 'sum='+s;})()");
    Eval(env, "q1.json", "JSON.stringify({a:1,b:[2,3],c:'中文'})");
    Eval(env, "q1.unicode", "'中文'.length + '|' + encodeURIComponent('中文')");

    Line("--- Q1b ES 新特性（逐条独立，单条失败不影响其他） ---");
    EvalBool(env, "es.optionalChaining", "(function(){var o={a:{b:7}};return o?.a?.b===7;})()");
    EvalBool(env, "es.nullish", "(function(){var x=null;var y=(x===null||x===undefined)?'d':x;return y==='d';})()");
    EvalBool(env, "es.bigint", "(function(){try{return (2n**64n).toString()==='18446744073709551616';}catch(e){return false;}})()");
    EvalBool(env, "es.namedGroup",
             "(function(){try{var m=/(?<y>\\d{4})-(?<m>\\d{2})/.exec('2026-10');"
             "return m.groups.y==='2026'&&m.groups.m==='10';}catch(e){return false;}})()");
    EvalBool(env, "es.unicodeProp",
             "(function(){try{return /^\\p{Script=Han}+$/u.test('中文');}catch(e){return false;}})()");
    EvalBool(env, "es.lookbehind",
             "(function(){try{return /(?<=\\u00a5)\\d+/.exec('\\u00a5123')[0]==='123';}catch(e){return false;}})()");
    EvalBool(env, "es.hasIndices",
             "(function(){try{return /a/d.exec('a').indices!==undefined;}catch(e){return false;}})()");
    EvalBool(env, "es.at", "(function(){try{return [1,2,3].at(-1)===3;}catch(e){return false;}})()");
    EvalBool(env, "es.replaceAll", "(function(){try{return 'a-b'.replaceAll('-','+')==='a+b';}catch(e){return false;}})()");
    EvalBool(env, "es.structuredClone", "(function(){try{return structuredClone({a:1}).a===1;}catch(e){return false;}})()");

    // ICU 是否被裁剪 —— 直接决定 \p{...} 类正则能不能用
    Line("--- Q1c ICU 依赖项（V8 可能裁掉 ICU） ---");
    EvalBool(env, "icu.propL",
             "(function(){try{return /^\\p{L}+$/u.test('abc');}catch(e){return false;}})()");
    EvalBool(env, "icu.propHan",
             "(function(){try{return /^\\p{Script=Han}+$/u.test('\\u4e2d\\u6587');}catch(e){return false;}})()");
    EvalBool(env, "icu.normalize",
             "(function(){try{return '\\u00e9'.normalize('NFD').length===2;}catch(e){return false;}})()");
    EvalBool(env, "icu.intl",
             "(function(){try{return new Intl.NumberFormat('zh-CN').format(1234.5).length>0;}catch(e){return false;}})()");
    EvalBool(env, "icu.toLocale",
             "(function(){try{return (1234.5).toLocaleString('zh-CN').length>0;}catch(e){return false;}})()");

    Line("--- Q3 正则：ArkTS 已知缺陷在 V8 上的表现 ---");
    // ArkTS 的 \b 对非 ASCII 判断错误、命名组取值错误，这两条是「正则下沉」的直接依据
    Eval(env, "re.asciiWordBoundary", "JSON.stringify('中文abc'.match(/\\babc\\b/g))");
    Eval(env, "re.cjkWordBoundary", "JSON.stringify('中文中文'.match(/\\b中文\\b/g))");
    Eval(env, "re.namedGroupValue", "(function(){var m=/(?<year>\\d{4})/.exec('年份2026');return m?m.groups.year:'NO_MATCH';})()");
    Eval(env, "re.lookbehindValue", "(function(){var m=/(?<=\\u00a5)\\d+/.exec('\\u00a599');return m?m[0]:'NO_MATCH';})()");
    Eval(env, "re.unicodePropValue",
         "(function(){try{var m='a中b文'.match(/\\p{Script=Han}+/gu);return m?m.join(''):'NO_MATCH';}"
         "catch(e){return 'THROWS:'+e.message;}})()");
    Eval(env, "re.cjkRange", "(function(){var m='a中b文'.match(/[\\u4e00-\\u9fa5]+/g);return m?m.join(''):'NO_MATCH';})()");
    Eval(env, "re.backtrack", "(function(){var s=new Array(30).join('a');var t0=Date.now();"
                              "var r=/a*a*a*a*a*b/.test(s);return 'matched='+r+' cost='+(Date.now()-t0)+'ms';})()");

    Line("--- Q2 JS 同步调用原生 ---");
    Eval(env, "q2.echo", "hostEcho('ping-from-js')");
    Eval(env, "q2.add", "String(hostAdd(3,4))");
    Eval(env, "q2.compose", "hostEcho('a')+'-'+hostAdd(10,20)");
    // 同步阻塞：JS 在表达式中间进入 C++ 阻塞，返回后继续 —— 这就是 java.ajax 的语义
    Eval(env, "q2.blocking",
         "(function(){var t0=Date.now();var ms=hostBlocking(30);"
         "var t1=Date.now();return 'blockedFor='+ms+' elapsed='+(t1-t0)+'ms';})()");
    // 阻塞期间作用域是否仍可用（能继续读全局）
    Eval(env, "q2.blockingScope",
         "(function(){var acc=0;for(var i=0;i<5;i++){acc+=hostBlocking(2);}return 'acc='+acc;})()");
}

std::string RunProbe() {
    gReport.clear();

    JSVM_InitOptions initOpts;
    memset(&initOpts, 0, sizeof(initOpts));
    JSVM_Status st = OH_JSVM_Init(&initOpts);
    // 重复调用会返回 JSVM_GENERIC_FAILURE（表示已初始化），属正常
    Line(std::string("init=") + StatusName(st));

    JSVM_VM vm = nullptr;
    st = OH_JSVM_CreateVM(nullptr, &vm);
    Line(std::string("createVm=") + StatusName(st));
    if (st != JSVM_OK || vm == nullptr) {
        return gReport;
    }

    JSVM_VMScope vmScope = nullptr;
    st = OH_JSVM_OpenVMScope(vm, &vmScope);
    Line(std::string("openVmScope=") + StatusName(st));
    if (st != JSVM_OK) {
        OH_JSVM_DestroyVM(vm);
        return gReport;
    }

    JSVM_Env env = nullptr;
    st = OH_JSVM_CreateEnv(vm, 0, nullptr, &env);
    Line(std::string("createEnv=") + StatusName(st));
    if (st != JSVM_OK || env == nullptr) {
        OH_JSVM_CloseVMScope(vm, vmScope);
        OH_JSVM_DestroyVM(vm);
        return gReport;
    }

    JSVM_EnvScope envScope = nullptr;
    st = OH_JSVM_OpenEnvScope(env, &envScope);
    Line(std::string("openEnvScope=") + StatusName(st));

    JSVM_VMInfo vmInfo;
    memset(&vmInfo, 0, sizeof(vmInfo));
    if (OH_JSVM_GetVMInfo(&vmInfo) == JSVM_OK) {
        Line(std::string("vmInfo.engine=") + (vmInfo.engine != nullptr ? vmInfo.engine : "?") +
             " version=" + (vmInfo.version != nullptr ? vmInfo.version : "?") +
             " api=" + std::to_string(vmInfo.apiVersion));
    }

    RegisterNatives(env);
    RunFeatureTests(env);

    // Scope 必须逆序关闭：HandleScope 已在各 Eval 内自管，这里只关 Env/VM
    if (envScope != nullptr) {
        OH_JSVM_CloseEnvScope(env, envScope);
    }
    OH_JSVM_CloseVMScope(vm, vmScope);
    OH_JSVM_DestroyVM(vm);
    Line("teardown=ok");
    return gReport;
}

/* ---------------- NAPI 导出 ---------------- */

napi_value RunProbeNapi(napi_env env, napi_callback_info info) {
    std::string report = RunProbe();
    napi_value out = nullptr;
    napi_create_string_utf8(env, report.c_str(), report.size(), &out);
    return out;
}

/* ---------------- 持久 VM：给 ArkTS 喂 JS 源码用 ----------------
 *
 * P0 的 runProbe 是一次性的（建 VM→测→销毁）。但真实场景需要在同一个 VM 里
 * 先加载库（MiniDom / cheerio），再跑书源脚本 —— 所以这里维护一个常驻 VM。
 *
 * 线程约束：JSVM 的 C-API 必须全部在同一个 JS 线程调用。我们只从 ArkTS 主线程
 * 调过来，天然满足。
 */

JSVM_VM gVm = nullptr;
JSVM_VMScope gVmScope = nullptr;
JSVM_Env gEnv = nullptr;
JSVM_EnvScope gEnvScope = nullptr;

bool EnsureVm() {
    if (gEnv != nullptr) {
        return true;
    }
    JSVM_InitOptions io;
    memset(&io, 0, sizeof(io));
    OH_JSVM_Init(&io); // 已初始化时返回 GENERIC_FAILURE，可忽略

    if (OH_JSVM_CreateVM(nullptr, &gVm) != JSVM_OK || gVm == nullptr) {
        return false;
    }
    if (OH_JSVM_OpenVMScope(gVm, &gVmScope) != JSVM_OK) {
        return false;
    }
    if (OH_JSVM_CreateEnv(gVm, 0, nullptr, &gEnv) != JSVM_OK || gEnv == nullptr) {
        return false;
    }
    if (OH_JSVM_OpenEnvScope(gEnv, &gEnvScope) != JSVM_OK) {
        return false;
    }
    // 常驻 VM 里也要有 hostSyncHttp，才能测跨层回调
    JSVM_HandleScope hs = nullptr;
    if (OH_JSVM_OpenHandleScope(gEnv, &hs) == JSVM_OK) {
        JSVM_Value global = nullptr;
        if (OH_JSVM_GetGlobal(gEnv, &global) == JSVM_OK && global != nullptr) {
            bool bound = BindFn(gEnv, global, "hostSyncHttp", HostSyncHttp);
            LOGI("hostSyncHttp bound=%{public}d", bound ? 1 : 0);
        }
        OH_JSVM_CloseHandleScope(gEnv, hs);
    }
    LOGI("persistent vm ready");
    return true;
}

bool gHasLastError = false;
std::string gLastError;

// 在常驻 VM 里执行源码，返回结果字符串；出错返回 "__ERR__:<msg>"
std::string EvalInVm(const char* src) {
    if (!EnsureVm()) {
        return "__ERR__:vm_not_ready";
    }
    JSVM_HandleScope hs = nullptr;
    if (OH_JSVM_OpenHandleScope(gEnv, &hs) != JSVM_OK) {
        return "__ERR__:open_handle_scope";
    }

    JSVM_Value code = nullptr;
    if (OH_JSVM_CreateStringUtf8(gEnv, src, strlen(src), &code) != JSVM_OK) {
        OH_JSVM_CloseHandleScope(gEnv, hs);
        return "__ERR__:create_string";
    }
    JSVM_Script script = nullptr;
    JSVM_Status st = OH_JSVM_CompileScript(gEnv, code, nullptr, 0, true, nullptr, &script);
    if (st != JSVM_OK) {
        std::string e = TakeException(gEnv);
        OH_JSVM_CloseHandleScope(gEnv, hs);
        return "__ERR__:compile:" + e;
    }
    JSVM_Value result = nullptr;
    st = OH_JSVM_RunScript(gEnv, script, &result);
    if (st != JSVM_OK) {
        std::string e = TakeException(gEnv);
        OH_JSVM_CloseHandleScope(gEnv, hs);
        return "__ERR__:run:" + e;
    }
    std::string s = ToStr(gEnv, result);
    OH_JSVM_CloseHandleScope(gEnv, hs);
    return s;
}

napi_value EvalScriptNapi(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);

    std::string result = "__ERR__:bad_args";
    if (argc >= 1) {
        size_t len = 0;
        if (napi_get_value_string_utf8(env, args[0], nullptr, 0, &len) == napi_ok) {
            std::vector<char> buf(len + 1, 0);
            if (napi_get_value_string_utf8(env, args[0], buf.data(), len + 1, &len) == napi_ok) {
                result = EvalInVm(buf.data());
            }
        }
    }
    napi_value out = nullptr;
    napi_create_string_utf8(env, result.c_str(), result.size(), &out);
    return out;
}

napi_value DestroyVmNapi(napi_env env, napi_callback_info info) {
    if (gEnv != nullptr) {
        if (gEnvScope != nullptr) {
            OH_JSVM_CloseEnvScope(gEnv, gEnvScope);
        }
        gEnv = nullptr;
        gEnvScope = nullptr;
    }
    if (gVm != nullptr) {
        if (gVmScope != nullptr) {
            OH_JSVM_CloseVMScope(gVm, gVmScope);
        }
        OH_JSVM_DestroyVM(gVm);
        gVm = nullptr;
        gVmScope = nullptr;
    }
    LOGI("persistent vm destroyed");
    return nullptr;
}

} // namespace

EXTERN_C_START
static napi_value Init(napi_env env, napi_value exports) {
    napi_property_descriptor desc[] = {
        {"runProbe", nullptr, RunProbeNapi, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"evalScript", nullptr, EvalScriptNapi, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"destroyVm", nullptr, DestroyVmNapi, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"setHttpHandler", nullptr, SetHttpHandlerNapi, nullptr, nullptr, nullptr, napi_default, nullptr},
    };
    napi_define_properties(env, exports, sizeof(desc) / sizeof(desc[0]), desc);
    return exports;
}
EXTERN_C_END

static napi_module p0JsvmModule = {
    .nm_version = 1,
    .nm_flags = 0,
    .nm_filename = nullptr,
    .nm_register_func = Init,
    .nm_modname = "p0jsvm",
    .nm_priv = nullptr,
    .reserved = {0},
};

extern "C" __attribute__((constructor)) void RegisterP0JsvmModule(void) {
    napi_module_register(&p0JsvmModule);
}
