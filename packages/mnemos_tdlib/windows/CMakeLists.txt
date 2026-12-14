# Bundles the prebuilt tdjson.dll (windows/bin/, put there by tools/fetch_tdlib.sh)
# next to the app executable. No native code is compiled here.
cmake_minimum_required(VERSION 3.14)
set(PROJECT_NAME "mnemos_tdlib")
project(${PROJECT_NAME} LANGUAGES NONE)

set(MNEMOS_TDJSON "${CMAKE_CURRENT_SOURCE_DIR}/bin/tdjson.dll")
if(NOT EXISTS "${MNEMOS_TDJSON}")
  message(FATAL_ERROR
    "mnemos_tdlib: ${MNEMOS_TDJSON} not found. Run: bash tools/fetch_tdlib.sh windows")
endif()

set(mnemos_tdlib_bundled_libraries "${MNEMOS_TDJSON}" PARENT_SCOPE)
