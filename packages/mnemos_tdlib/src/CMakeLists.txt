# The Flutter tooling requires that developers have CMake 3.10 or later
# installed. You should not increase this version, as doing so will cause
# the plugin to fail to compile for some customers of the plugin.
cmake_minimum_required(VERSION 3.10)

project(mnemos_tdlib_library VERSION 0.0.1 LANGUAGES C)

add_library(mnemos_tdlib SHARED
  "mnemos_tdlib.c"
)

set_target_properties(mnemos_tdlib PROPERTIES
  PUBLIC_HEADER mnemos_tdlib.h
  OUTPUT_NAME "mnemos_tdlib"
)

target_compile_definitions(mnemos_tdlib PUBLIC DART_SHARED_LIB)

if (ANDROID)
  # Support Android 15 16k page size
  target_link_options(mnemos_tdlib PRIVATE "-Wl,-z,max-page-size=16384")
endif()
