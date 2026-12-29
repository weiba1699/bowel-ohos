cmake_minimum_required(VERSION 3.4.1)
project(entry)

set(NATIVERENDER_ROOT_PATH ${CMAKE_CURRENT_SOURCE_DIR})

include_directories(${NATIVERENDER_ROOT_PATH}
                    ${NATIVERENDER_ROOT_PATH}/include)

# Windows 下 hvigor 6.26 的 BuildNativeWithNinja 在
# CMAKE_LIBRARY_OUTPUT_DIRECTORY 恰好等于它自己的期望目录时，
# PathUtil.checkCopyPathIsSame 因 dev/ino 为 0 判定失败，随后对同一路径
# 做 hardlink/copy，失败并把刚链接好的 libentry.so 删掉。把产物先放到
# CMake 自己的工作目录，hvigor 的同步步骤就会正常把它拷到期望位置。
# 必须写在 add_library 之前：目标创建时才会读取这个变量。
set(CMAKE_LIBRARY_OUTPUT_DIRECTORY "${CMAKE_CURRENT_BINARY_DIR}/native-out")

add_library(entry SHARED entry.cpp)
# Keep NAPI symbols in the local build; Hvigor strips the packaged library.
target_compile_options(entry PRIVATE -g)

# libbowel.so is loaded with dlopen at runtime; it is produced by the core line
# and packaged into the HAP's native library directory.
target_link_libraries(entry PUBLIC libace_napi.z.so libhilog_ndk.z.so libdl.so)
