# Bundles the prebuilt libtdjson.so (linux/lib/, put there by tools/fetch_tdlib.sh)
# into the app's lib/ folder. No native code is compiled here.
cmake_minimum_required(VERSION 3.10)
set(PROJECT_NAME "mnemos_tdlib")
project(${PROJECT_NAME} LANGUAGES NONE)

set(MNEMOS_TDJSON "${CMAKE_CURRENT_SOURCE_DIR}/lib/libtdjson.so")
if(NOT EXISTS "${MNEMOS_TDJSON}")
  message(FATAL_ERROR
    "mnemos_tdlib: ${MNEMOS_TDJSON} not found. Run: bash tools/fetch_tdlib.sh linux")
endif()

set(mnemos_tdlib_bundled_libraries "${MNEMOS_TDJSON}" PARENT_SCOPE)
