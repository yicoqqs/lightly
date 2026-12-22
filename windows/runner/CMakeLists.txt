cmake_minimum_required(VERSION 3.21)
project(runner LANGUAGES CXX)

# Define the application target. To change its name, change BINARY_NAME in the
# top-level CMakeLists.txt, not the value here, or `flutter run` will no longer
# work.
#
# Any new source files that you add to the application should be added here.
add_library(${BINARY_NAME} SHARED
  "browser_passwords.cpp"
  "cast_window.cpp"
  "cef_browser.cpp"
  "douyin_webview.cpp"
  "flutter_window.cpp"
  "main.cpp"
  "quark_login_window.cpp"
  "utils.cpp"
  "win32_window.cpp"
  "windows_default_browser.cpp"
  "${FLUTTER_MANAGED_DIR}/generated_plugin_registrant.cc"
  "Runner.rc"
  "runner.exe.manifest"
)
set_source_files_properties("cast_window.cpp" PROPERTIES COMPILE_OPTIONS "/utf-8")
set_source_files_properties("Runner.rc" PROPERTIES
  OBJECT_DEPENDS "${CMAKE_CURRENT_SOURCE_DIR}/resources/app_icon.ico"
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

# Add dependency libraries and include directories. Add any application-specific
# dependencies here.
target_link_libraries(${BINARY_NAME} PRIVATE flutter flutter_wrapper_app)
target_link_libraries(${BINARY_NAME} PRIVATE "dwmapi.lib" "gdiplus.lib" "shell32.lib" "comctl32.lib" "propsys.lib" "advapi32.lib" "ole32.lib")
target_include_directories(${BINARY_NAME} PRIVATE "${CMAKE_SOURCE_DIR}")

target_include_directories(${BINARY_NAME} PRIVATE "${CMAKE_CURRENT_BINARY_DIR}")
include(../../native/web_video_controls.cmake)
include(../../native/web_playback_preferences.cmake)
set_property(SOURCE cef_browser.cpp APPEND PROPERTY OBJECT_DEPENDS "${web_video_controls_header}")
set_property(SOURCE cef_browser.cpp APPEND PROPERTY OBJECT_DEPENDS "${web_playback_preferences_header}")

include(cef.cmake)

add_library(clear_video_player SHARED
  video_player.cpp video_picture.cpp video_picture_view.cpp video_picture.rc)
# The cached Ninja build may not recognize localized MSVC /showIncludes output.
# Rebuild the player and the panel together when the embedded view changes.
set_property(SOURCE video_player.cpp video_picture.cpp video_picture_view.cpp
  APPEND PROPERTY OBJECT_DEPENDS
  "${CMAKE_CURRENT_SOURCE_DIR}/video_picture.h"
  "${CMAKE_CURRENT_SOURCE_DIR}/video_picture_view.h"
  "${CMAKE_CURRENT_SOURCE_DIR}/video_picture_resource.h")
set_property(SOURCE video_picture.rc APPEND PROPERTY OBJECT_DEPENDS
  "${CMAKE_CURRENT_SOURCE_DIR}/video_picture_resource.h")
target_compile_features(clear_video_player PRIVATE cxx_std_17)
target_compile_options(clear_video_player PRIVATE /W4 /WX /wd4191 /utf-8 /EHsc)
set_property(TARGET clear_video_player PROPERTY
  MSVC_RUNTIME_LIBRARY "MultiThreaded$<$<CONFIG:Debug>:Debug>")
target_link_libraries(clear_video_player PRIVATE user32 gdi32 gdiplus comctl32 dwmapi advapi32 dxgi)
add_dependencies(${BINARY_NAME}_runtime clear_video_player)
install(TARGETS clear_video_player RUNTIME DESTINATION "${CMAKE_INSTALL_PREFIX}"
  COMPONENT Runtime)

set(LIBMPV_RUNTIME "${CMAKE_SOURCE_DIR}/../.tools/libmpv/libmpv-2.dll"
  CACHE FILEPATH "Path to the libmpv Windows runtime")
if(EXISTS "${LIBMPV_RUNTIME}")
  add_custom_command(TARGET clear_video_player POST_BUILD
    COMMAND "${CMAKE_COMMAND}" -E copy_if_different "${LIBMPV_RUNTIME}"
      "$<TARGET_FILE_DIR:clear_video_player>/libmpv-2.dll"
    VERBATIM)
  install(FILES "${LIBMPV_RUNTIME}" DESTINATION "${CMAKE_INSTALL_PREFIX}"
    RENAME "libmpv-2.dll" COMPONENT Runtime)
  get_filename_component(LIBMPV_DIRECTORY "${LIBMPV_RUNTIME}" DIRECTORY)
  if(EXISTS "${LIBMPV_DIRECTORY}/LICENSE.LGPL")
    add_custom_command(TARGET clear_video_player POST_BUILD
      COMMAND "${CMAKE_COMMAND}" -E copy_if_different "${LIBMPV_DIRECTORY}/LICENSE.LGPL"
        "$<TARGET_FILE_DIR:clear_video_player>/LICENSE.LGPL" VERBATIM)
    install(FILES "${LIBMPV_DIRECTORY}/LICENSE.LGPL"
      DESTINATION "${CMAKE_INSTALL_PREFIX}" COMPONENT Runtime)
  endif()
endif()

# Uninstall cleanup must work without Flutter/CEF or a separately installed CRT.
add_executable(lightly_cleanup WIN32 cleanup_main.cpp uninstall_cleanup.cpp)
target_compile_features(lightly_cleanup PRIVATE cxx_std_17)
target_compile_options(lightly_cleanup PRIVATE /W4 /WX /utf-8 /EHsc)
target_compile_definitions(lightly_cleanup PRIVATE UNICODE _UNICODE NOMINMAX)
set_property(TARGET lightly_cleanup PROPERTY MSVC_RUNTIME_LIBRARY "MultiThreaded$<$<CONFIG:Debug>:Debug>")
target_link_libraries(lightly_cleanup PRIVATE shell32 ole32 advapi32)
add_dependencies(${BINARY_NAME}_runtime lightly_cleanup)
install(TARGETS lightly_cleanup RUNTIME DESTINATION "${CMAKE_INSTALL_PREFIX}" COMPONENT Runtime)

add_executable(windows_cleanup_test EXCLUDE_FROM_ALL ../../test/windows_cleanup_test.cpp uninstall_cleanup.cpp)
target_compile_features(windows_cleanup_test PRIVATE cxx_std_17)
target_compile_options(windows_cleanup_test PRIVATE /W4 /WX /utf-8 /EHsc)
target_compile_definitions(windows_cleanup_test PRIVATE UNICODE _UNICODE NOMINMAX)
target_include_directories(windows_cleanup_test PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}")
set_property(TARGET windows_cleanup_test PROPERTY MSVC_RUNTIME_LIBRARY "MultiThreaded$<$<CONFIG:Debug>:Debug>")

# Exercise the host window without building the application or starting Dart.
# Keep test binaries out of the Release directory used by the installer.
add_executable(windows_display_metrics_test EXCLUDE_FROM_ALL
  ../../test/windows_display_metrics_test.cpp win32_window.cpp runner.exe.manifest)
apply_standard_settings(windows_display_metrics_test)
target_include_directories(windows_display_metrics_test PRIVATE
  "${CMAKE_CURRENT_SOURCE_DIR}" "${FLUTTER_MANAGED_DIR}/ephemeral")
target_link_libraries(windows_display_metrics_test PRIVATE
  "${FLUTTER_LIBRARY}.lib" dwmapi advapi32)
set_target_properties(windows_display_metrics_test PROPERTIES
  RUNTIME_OUTPUT_DIRECTORY "${CMAKE_CURRENT_BINARY_DIR}/tests")
add_custom_command(TARGET windows_display_metrics_test POST_BUILD
  COMMAND "${CMAKE_COMMAND}" -E copy_if_different "${FLUTTER_LIBRARY}"
    "$<TARGET_FILE_DIR:windows_display_metrics_test>" VERBATIM)

# Run the Flutter tool portions of the build. This must not be removed.
add_dependencies(${BINARY_NAME} flutter_assemble)
