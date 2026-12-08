cmake_minimum_required(VERSION 3.13)
project(runner LANGUAGES C CXX)

# Define the application target. To change its name, change BINARY_NAME in the
# top-level CMakeLists.txt, not the value here, or `flutter run` will no longer
# work.
#
# Any new source files that you add to the application should be added here.
add_executable(${BINARY_NAME}
  "main.cc"
  "my_application.cc"
  "browser_host.cc"
  "credential_vault.cc"
  "${FLUTTER_MANAGED_DIR}/generated_plugin_registrant.cc"
)

# Apply the standard set of build settings. This can be removed for applications
# that need different build settings.
apply_standard_settings(${BINARY_NAME})

# Add preprocessor definitions for the application ID.
add_definitions(-DAPPLICATION_ID="${APPLICATION_ID}")

# Add dependency libraries. Add any application-specific dependencies here.
target_link_libraries(${BINARY_NAME} PRIVATE flutter)
target_link_libraries(${BINARY_NAME} PRIVATE PkgConfig::GTK)

target_include_directories(${BINARY_NAME} PRIVATE "${CMAKE_SOURCE_DIR}" "${CMAKE_CURRENT_BINARY_DIR}")
include(../../native/web_video_controls.cmake)
include(../../native/web_playback_preferences.cmake)
set_property(SOURCE browser_host.cc APPEND PROPERTY OBJECT_DEPENDS "${web_video_controls_header}")
set_property(SOURCE browser_host.cc APPEND PROPERTY OBJECT_DEPENDS "${web_playback_preferences_header}")

set(CEF_ROOT "$ENV{CEF_ROOT}" CACHE PATH "Path to the Linux x64 CEF SDK")
if(NOT EXISTS "${CEF_ROOT}/Release/libcef.so")
  message(FATAL_ERROR "Set CEF_ROOT to the unpacked Linux x64 CEF SDK.")
endif()
list(APPEND CMAKE_MODULE_PATH "${CEF_ROOT}/cmake")
find_package(CEF REQUIRED)
find_package(X11 REQUIRED)
add_subdirectory("${CEF_LIBCEF_DLL_WRAPPER_PATH}" libcef_dll_wrapper)
target_compile_features(${BINARY_NAME} PRIVATE cxx_std_20)
target_include_directories(${BINARY_NAME} SYSTEM PRIVATE "${CEF_ROOT}")
target_link_libraries(${BINARY_NAME} PRIVATE
  libcef_dll_wrapper "${CEF_ROOT}/Release/libcef.so" X11::X11 X11::Xext
)

set_target_properties(${BINARY_NAME} PROPERTIES INSTALL_RPATH "$ORIGIN:$ORIGIN/lib")
