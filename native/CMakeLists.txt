cmake_minimum_required(VERSION 3.16)
project(garnet_audio LANGUAGES C)
if(CMAKE_SYSTEM_NAME MATCHES "^(iOS|tvOS|visionOS)$")
    enable_language(OBJC)
    set_source_files_properties(bridge.c PROPERTIES LANGUAGE OBJC)
endif()
if(MSVC)
    # Crystal links with the dynamic CRT, and src/garnet-audio.cr expects
    # build/garnet-audio.lib whatever configuration the Visual Studio
    # generator builds (it otherwise nests archives in build/<Config>/).
    set(CMAKE_MSVC_RUNTIME_LIBRARY MultiThreadedDLL)
    foreach(config IN ITEMS "" _DEBUG _RELEASE _RELWITHDEBINFO _MINSIZEREL)
        set(CMAKE_ARCHIVE_OUTPUT_DIRECTORY${config} ${CMAKE_BINARY_DIR})
    endforeach()
endif()
add_library(garnet-audio STATIC bridge.c)
target_compile_features(garnet-audio PRIVATE c_std_11)
if(MSVC)
    # bridge.c uses <stdatomic.h>, which MSVC gates behind this flag.
    target_compile_options(garnet-audio PRIVATE /experimental:c11atomics)
endif()
