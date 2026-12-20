cmake_minimum_required(VERSION 3.14)
project(runner LANGUAGES CXX)

# Define the application target. To change its name, change BINARY_NAME in the
# top-level CMakeLists.txt, not the value here, or `flutter run` will no longer
# work.
#
# Any new source files that you add to the application should be added here.
add_executable(${BINARY_NAME} WIN32
  "crash_guard.cpp"
  "flutter_window.cpp"
  "key_printer.cpp"
  "main.cpp"
  "utils.cpp"
  "win32_window.cpp"
  "${FLUTTER_MANAGED_DIR}/generated_plugin_registrant.cc"
  "Runner.rc"
  "runner.exe.manifest"
)

# Apply the standard set of build settings. This can be removed for applications
# that need different build settings.
apply_standard_settings(${BINARY_NAME})

# Add preprocessor definitions for the build version.
target_compile_definitions(${BINARY_NAME} PRIVATE "FLUTTER_VERSION=\"${FLUTTER_VERSION}\"")
target_compile_definitions(${BINARY_NAME} PRIVATE "FLUTTER_VERSION_MAJOR=${FLUTTER_VERSION_MAJOR}")
target_compile_definitions(${BINARY_NAME} PRIVATE "FLUTTER_VERSION_MINOR=${FLUTTER_VERSION_MINOR}")
target_compile_definitions(${BINARY_NAME} PRIVATE "FLUTTER_VERSION_PATCH=${FLUTTER_VERSION_PATCH}")
target_compile_definitions(${BINARY_NAME} PRIVATE "FLUTTER_VERSION_BUILD=${FLUTTER_VERSION_BUILD}")

# Disable Windows macros that collide with C++ standard library functions.
target_compile_definitions(${BINARY_NAME} PRIVATE "NOMINMAX")

# The app's test backend (docs/ARCHITECTURE.md, section 10): a build given
# --dart-define=MNEMOS_TEST_BACKEND=inmemory gets its own single-instance
# mutex (main.cpp), in the Debug configuration only - as in Dart, where the
# definition does nothing outside a debug build. The Flutter tool passes the
# definitions base64-encoded; the text below is that one definition.
include("${FLUTTER_MANAGED_DIR}/ephemeral/generated_config.cmake" OPTIONAL)
string(FIND "${FLUTTER_TOOL_ENVIRONMENT}"
  "TU5FTU9TX1RFU1RfQkFDS0VORD1pbm1lbW9yeQ==" MNEMOS_TEST_BACKEND_AT)
if(NOT MNEMOS_TEST_BACKEND_AT EQUAL -1)
  target_compile_definitions(${BINARY_NAME} PRIVATE
    "$<$<CONFIG:Debug>:MNEMOS_TEST_BACKEND>")
endif()

# Add dependency libraries and include directories. Add any application-specific
# dependencies here.
target_link_libraries(${BINARY_NAME} PRIVATE flutter flutter_wrapper_app)
target_link_libraries(${BINARY_NAME} PRIVATE "dwmapi.lib")
# WTSRegisterSessionNotification: lock together with Windows (8.5).
target_link_libraries(${BINARY_NAME} PRIVATE "wtsapi32.lib")
# PrintDlgEx: the recovery key is printed by GDI (key_printer.cpp).
target_link_libraries(${BINARY_NAME} PRIVATE "comdlg32.lib")
target_include_directories(${BINARY_NAME} PRIVATE "${CMAKE_SOURCE_DIR}")

# Run the Flutter tool portions of the build. This must not be removed.
add_dependencies(${BINARY_NAME} flutter_assemble)
