# P0 JSVM 最小验证
#
# 目标只有一个：证明「JSVM(V8) 能跑 + 能同步回调原生 + 正则能力完整」，
# 不做工程化封装，不做异常恢复，够用即止。

cmake_minimum_required(VERSION 3.5.0)
project(p0jsvm)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)

# NDK 根目录：hvigor 一般注入 OHOS_SDK_NATIVE；不要写死本机绝对路径
if(DEFINED ENV{OHOS_SDK_NATIVE})
    set(NATIVE_ROOT $ENV{OHOS_SDK_NATIVE})
elseif(DEFINED OHOS_SDK_NATIVE)
    set(NATIVE_ROOT ${OHOS_SDK_NATIVE})
else()
    message(FATAL_ERROR "OHOS_SDK_NATIVE is not set; run the build through hvigor/DevEco Studio")
endif()

message(STATUS "P0 JSVM: NATIVE_ROOT = ${NATIVE_ROOT}")

include_directories(${NATIVE_ROOT}/sysroot/usr/include)
include_directories(${NATIVE_ROOT}/sysroot/usr/include/napi)
include_directories(${NATIVE_ROOT}/sysroot/usr/include/ark_runtime)

add_library(p0jsvm SHARED napi_init.cpp)

target_link_libraries(p0jsvm PUBLIC
    libace_napi.z.so
    libjsvm.so
    libhilog_ndk.z.so
)
