# Configures and builds this shard's native library in native/build (Release).
#
#     cmake -P native/build.cmake
#
# One command, so it works as the shard.yml postinstall everywhere: shards
# runs postinstall scripts without a shell on Windows, where `a && b` would
# reach CMake as arguments.
cmake_minimum_required(VERSION 3.16)
set(source "${CMAKE_CURRENT_LIST_DIR}")
execute_process(
    COMMAND "${CMAKE_COMMAND}" -S "${source}" -B "${source}/build" -DCMAKE_BUILD_TYPE=Release
    RESULT_VARIABLE result)
if(NOT result EQUAL 0)
    message(FATAL_ERROR "Configuring ${source} failed (${result})")
endif()
execute_process(
    COMMAND "${CMAKE_COMMAND}" --build "${source}/build" --config Release --parallel 6
    RESULT_VARIABLE result)
if(NOT result EQUAL 0)
    message(FATAL_ERROR "Building ${source} failed (${result})")
endif()
