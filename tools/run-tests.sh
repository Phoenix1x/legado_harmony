#!/usr/bin/env bash
# 跑单元测试（hypium / ohosTest）。
#
# 为什么要有这个脚本：单元测试的流程是「编译 ohosTest → 装到设备 → aa test」，
# 三条命令、路径还跟 DevEco Studio 的安装位置绑死。手敲一遍很烦，
# 写脚本就一条命令。
#
# 用法：
#   tools/run-tests.sh                    # 跑全部单元测试（默认第一个模拟器）
#   tools/run-tests.sh --device <串>      # 指定设备
#   tools/run-tests.sh --case 窗口         # 只跑名字里含「窗口」的用例
#
# 退出码：0 = 全过，1 = 有失败，2 = 环境没准备好
#
# ── 为什么测试跑在设备上而不是 PC 上 ──
# ArkTS 的「本地单元测试」虽然能脱离设备跑，但用不了 @kit.* 的系统 API，
# 而本项目的逻辑大量依赖 RDB、TTS、AVSession 这些平台能力。
# ohosTest（设备侧）能测全，且**跑在模拟器上就行，不必占用真机**——
# 这正是「减少实机测试」的落点。

set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PROJ="$ROOT/legado-harmony"
DEVICE=""
CASE=""

while [ $# -gt 0 ]; do
  case "$1" in
    --device) DEVICE="$2"; shift 2 ;;
    --case)   CASE="$2"; shift 2 ;;
    -h|--help) sed -n '2,22p' "${BASH_SOURCE[0]}"; exit 0 ;;
    *) echo "未知参数: $1" >&2; exit 2 ;;
  esac
done

# ── 找 DevEco Studio ──
find_deveco() {
  if [ -n "${DEVECO_HOME:-}" ] && [ -d "$DEVECO_HOME/sdk" ]; then
    echo "$DEVECO_HOME"
    return 0
  fi
  if [ -n "${DEVECO_SDK_HOME:-}" ] && [ -d "$DEVECO_SDK_HOME" ]; then
    # DEVECO_SDK_HOME 指向 sdk，往上两级是安装根
    echo "$(cd "$DEVECO_SDK_HOME/../.." && pwd)"
    return 0
  fi
  for c in "/c/Program Files/DevEco Studio"* "/c/Program Files/Huawei/DevEco Studio"*; do
    [ -d "$c/sdk" ] && { echo "$c"; return 0; }
  done
  return 1
}

DEVECO="$(find_deveco)" || {
  echo "找不到 DevEco Studio。设 DEVECO_SDK_HOME 或 DEVECO_HOME 后重试。" >&2
  exit 2
}
SDK="$DEVECO/sdk"
HVIGOR_JS="$DEVECO/tools/hvigor/bin/hvigorw.js"
HDC="$SDK/default/openharmony/toolchains/hdc.exe"

[ -f "$HVIGOR_JS" ] || { echo "找不到 hvigor: $HVIGOR_JS" >&2; exit 2; }
[ -f "$HDC" ] || { echo "找不到 hdc: $HDC" >&2; exit 2; }

# ── 选设备 ──
if [ -z "$DEVICE" ]; then
  DEVICE="$("$HDC" list targets 2>/dev/null | grep -vE "^\[|^$" | head -1 | tr -d '\r')"
fi
[ -n "$DEVICE" ] || { echo "没有可用设备（hdc list targets 为空）" >&2; exit 2; }
echo "设备: $DEVICE"

# ── 编译 ohosTest ──
echo "── 编译 ohosTest ──"
export DEVECO_SDK_HOME="$(cygpath -w "$SDK" 2>/dev/null || echo "$SDK")"
cd "$PROJ" || exit 2

# ── 同步规则引擎源码到测试 HAP ──
# 单测要跑 rules.js / minidom.js，而且必须跑**当前源码**。
# 用 createModuleContext('entry') 读到的是设备上「已安装主 App」的 rawfile——源码改了、
# 甚至回退到 bug 版本，它都不会变。实测过：把 rules.js 回退到修复前再跑，用 'entry'
# 时 7 条用例照样全绿，反向验证完全失效。
# 所以这里复制一份进 ohosTest，让测试 HAP 自包含（副本不入库，见仓库 .gitignore）。
OHOS_RAW="$PROJ/entry/src/ohosTest/resources/rawfile"
mkdir -p "$OHOS_RAW"
cp -f "$PROJ/appcore/src/main/resources/rawfile/minidom.js" "$OHOS_RAW/minidom.js"
cp -f "$PROJ/appcore/src/main/resources/rawfile/rules.js" "$OHOS_RAW/rules.js"

if ! node "$HVIGOR_JS" --mode module -p module=entry@ohosTest -p product=default \
        assembleHap --no-daemon 2>&1 | grep -E "BUILD SUCCESSFUL|ERROR|Error Message"; then
  :
fi

HAP="$PROJ/entry/build/default/outputs/ohosTest/entry-ohosTest-signed.hap"
[ -f "$HAP" ] || { echo "编译产物不存在: $HAP" >&2; exit 2; }
# hdc 是 Windows 程序，不认 Git Bash 的 /d/... 路径，要转成 Windows 路径。
# 不转的话它会拼成「D:\...\D:/...」，报「no such file or directory」。
HAP_WIN="$(cygpath -w "$HAP" 2>/dev/null || echo "$HAP")"

# ── 装 ──
echo "── 安装 ──"
"$HDC" -t "$DEVICE" install -r "$HAP_WIN" 2>&1 | tail -1

# ── 跑 ──
echo "── 执行 ──"
ARGS="aa test -b com.legado.probe -m entry_test -s unittest OpenHarmonyTestRunner -s timeout 120000"
if [ -n "$CASE" ]; then
  # hypium 的 aa test 支持 -s class / -s test 过滤；这里先按用例名粗筛
  ARGS="$ARGS -s test $CASE"
fi
OUT="$("$HDC" -t "$DEVICE" shell "$ARGS" 2>&1)"
echo "$OUT" | grep -E "OHOS_REPORT_RESULT|OHOS_REPORT_CODE|stream=Error" | head -40

SUMMARY="$(echo "$OUT" | grep -oE 'Tests run: [0-9]+, Failure: [0-9]+, Error: [0-9]+, Pass: [0-9]+, Ignore: [0-9]+' | tail -1)"
if [ -z "$SUMMARY" ]; then
  echo "没有拿到测试结果摘要" >&2
  exit 2
fi
echo "── 结果 ──"
echo "$SUMMARY"
FAIL="$(echo "$SUMMARY" | sed -E 's/.*Failure: ([0-9]+).*/\1/')"
ERR="$(echo "$SUMMARY" | sed -E 's/.*Error: ([0-9]+).*/\1/')"
if [ "$FAIL" = "0" ] && [ "$ERR" = "0" ]; then
  echo "单元测试：PASS"
  exit 0
fi
echo "单元测试：FAIL" >&2
exit 1
