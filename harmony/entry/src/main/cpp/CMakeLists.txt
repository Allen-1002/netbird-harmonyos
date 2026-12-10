cmake_minimum_required(VERSION 3.16)
project(nbbridge)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)

add_library(nbbridge SHARED napi_bridge.cpp)

# libnetbird.so（Go 核心）不在链接期依赖，运行时由 napi_bridge.cpp dlopen。
# 它位于 entry/libs/arm64-v8a/，会被自动打包进 HAP。
target_link_libraries(nbbridge PUBLIC libace_napi.z.so libhilog_ndk.z.so)
