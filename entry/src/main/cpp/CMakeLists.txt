cmake_minimum_required(VERSION 3.5.0)
project(copymanga_sr)

set(NATIVERENDER_ROOT_PATH ${CMAKE_CURRENT_SOURCE_DIR})

include_directories(${NATIVERENDER_ROOT_PATH})

add_library(entry SHARED
    napi_init.cpp
    sr_engine.cpp)

# libxengine 是系统库（华为设备自带）—— 不静态链接，运行时 dlopen 按需加载，
# 否则在模拟器等没有该库的环境里，libentry.so 整体加载失败。
target_link_libraries(entry PUBLIC
    libace_napi.z.so
    libhilog_ndk.z.so
    libEGL.so
    libGLESv3.so)
