if(NOT CMAKE_SIZEOF_VOID_P EQUAL 8 OR FLUTTER_TARGET_PLATFORM STREQUAL "windows-arm64"
   OR CMAKE_GENERATOR_PLATFORM MATCHES "^[Aa][Rr][Mm]")
  message(FATAL_ERROR "The bundled CEF build requires Windows x64.")
endif()

# GodwinMix CEF build with H.264 and AAC enabled.
set(CEF_VERSION "154.0.34+g14c5a08+chromium-154.0.8037.98")
set(CEF_ARCHIVE "cef_binary_${CEF_VERSION}_windows64_minimal")
set(CEF_CACHE "${CMAKE_SOURCE_DIR}/../.tools/cef")
set(CEF_ROOT "${CEF_CACHE}/${CEF_ARCHIVE}")
set(CEF_SHA256 "af1f188711b4e9220c87e2a90377d5bddd70e163909070dd81f6f3bb2fc884ce")
if(DEFINED ENV{CLEAR_DOWNLOAD_CEF_SDK})
  set(CLEAR_DOWNLOAD_CEF_SDK "$ENV{CLEAR_DOWNLOAD_CEF_SDK}")
endif()
set(CLEAR_DOWNLOAD_CEF_SDK "${CLEAR_DOWNLOAD_CEF_SDK}" CACHE PATH
  "Path to a complete custom Windows x64 CEF SDK")
if(CLEAR_DOWNLOAD_CEF_SDK)
  get_filename_component(CEF_ROOT "${CLEAR_DOWNLOAD_CEF_SDK}" ABSOLUTE)
  foreach(required_file IN ITEMS cmake/FindCEF.cmake include/cef_version.h
      Release/libcef.dll Release/libcef.lib Release/bootstrap.exe Resources/icudtl.dat)
    if(NOT EXISTS "${CEF_ROOT}/${required_file}")
      message(FATAL_ERROR "Incomplete custom CEF SDK: ${CEF_ROOT}/${required_file}")
    endif()
  endforeach()
  file(STRINGS "${CEF_ROOT}/include/cef_version.h" cef_branch
    REGEX "^#define CHROME_VERSION_BUILD +(8037|8078)$")
  if(NOT cef_branch)
    message(FATAL_ERROR "The custom CEF SDK must use Chromium branch 8037 or 8078.")
  endif()
elseif(NOT EXISTS "${CEF_ROOT}/.verified-${CEF_SHA256}")
  file(MAKE_DIRECTORY "${CEF_CACHE}")
  file(LOCK "${CEF_CACHE}/prepare.lock" GUARD FILE TIMEOUT 120)
  if(NOT EXISTS "${CEF_ROOT}/.verified-${CEF_SHA256}")
    set(archive "${CEF_ROOT}.tar.bz2")
    if(EXISTS "${archive}")
      file(SHA256 "${archive}" actual_hash)
    endif()
    if(NOT actual_hash STREQUAL CEF_SHA256)
      string(REPLACE "+" "%2B" archive_url "${CEF_ARCHIVE}")
      file(DOWNLOAD "https://github.com/psmux/godwinmix-cef/releases/download/cef-154.0.34/${archive_url}.tar.bz2"
        "${archive}.part" TLS_VERIFY ON EXPECTED_HASH "SHA256=${CEF_SHA256}"
        INACTIVITY_TIMEOUT 60 TIMEOUT 3600)
      file(RENAME "${archive}.part" "${archive}")
    endif()
    find_program(CEF_TAR_EXECUTABLE NAMES tar.exe REQUIRED)
    execute_process(COMMAND "${CEF_TAR_EXECUTABLE}" -xf "${archive}" -C "${CEF_CACHE}"
      RESULT_VARIABLE extract_result)
    if(NOT extract_result EQUAL 0)
      message(FATAL_ERROR "Unable to extract the CEF SDK.")
    endif()
    file(WRITE "${CEF_ROOT}/.verified-${CEF_SHA256}" "")
  endif()
endif()

set(CMAKE_MODULE_PATH "${CEF_ROOT}/cmake" ${CMAKE_MODULE_PATH})
set(PROJECT_ARCH x86_64)
set(CEF_RUNTIME_LIBRARY_FLAG "/MD" CACHE STRING "MSVC runtime used by Flutter and CEF")
set(USE_ATL OFF CACHE BOOL "Enable ATL in CEF")
find_package(CEF REQUIRED)
add_subdirectory("${CEF_LIBCEF_DLL_WRAPPER_PATH}" libcef_dll_wrapper)
target_compile_features(${BINARY_NAME} PRIVATE cxx_std_20)
target_include_directories(${BINARY_NAME} SYSTEM PRIVATE "${CEF_ROOT}")
target_link_libraries(${BINARY_NAME} PRIVATE libcef_dll_wrapper
  "${CEF_LIB_RELEASE}" ${CEF_STANDARD_LIBS} urlmon oleaut32)
target_link_options(${BINARY_NAME} PRIVATE /DELAYLOAD:libcef.dll)

# CEF's bootstrap loads the DLL of the same name and supplies the sandbox.
set(CEF_BUNDLE_FILES "${CEF_BINARY_FILES}")
list(TRANSFORM CEF_BUNDLE_FILES PREPEND "${CEF_BINARY_DIR_RELEASE}/")
list(REMOVE_ITEM CEF_RESOURCE_FILES locales)
list(TRANSFORM CEF_RESOURCE_FILES PREPEND "${CEF_RESOURCE_DIR}/")
set(CEF_BUNDLE_DIR "$<TARGET_FILE_DIR:${BINARY_NAME}>")
add_executable(set_bootstrap_icon set_bootstrap_icon.cpp)
target_compile_features(set_bootstrap_icon PRIVATE cxx_std_17)
set_target_properties(set_bootstrap_icon PROPERTIES
  RUNTIME_OUTPUT_DIRECTORY "${CMAKE_CURRENT_BINARY_DIR}/tools")
set(CEF_LAUNCHER "${CMAKE_CURRENT_BINARY_DIR}/$<CONFIG>/launcher/${BINARY_NAME}.exe")
set(CEF_LAUNCHER_MANIFEST "${CMAKE_CURRENT_SOURCE_DIR}/runner.exe.manifest")
add_custom_command(OUTPUT "${CEF_LAUNCHER}"
  COMMAND "${CMAKE_COMMAND}" -E make_directory "${CMAKE_CURRENT_BINARY_DIR}/$<CONFIG>/launcher"
  COMMAND "${CMAKE_COMMAND}" -E copy "${CEF_BINARY_DIR_RELEASE}/bootstrap.exe" "${CEF_LAUNCHER}"
  COMMAND set_bootstrap_icon "${CEF_LAUNCHER}" "${CMAKE_CURRENT_SOURCE_DIR}/resources/app_icon.ico"
    "$<TARGET_FILE:${BINARY_NAME}>"
  # Windows reads DPI awareness from the process executable, not the runner DLL.
  COMMAND "${CMAKE_MT}" -nologo -manifest "${CEF_LAUNCHER_MANIFEST}"
    "-updateresource:${CEF_LAUNCHER};#1"
  DEPENDS set_bootstrap_icon ${BINARY_NAME} "${CEF_BINARY_DIR_RELEASE}/bootstrap.exe"
    "${CMAKE_CURRENT_SOURCE_DIR}/resources/app_icon.ico" "${CEF_LAUNCHER_MANIFEST}"
  VERBATIM)
add_custom_target(${BINARY_NAME}_runtime ALL
  COMMAND "${CMAKE_COMMAND}" -E copy_if_different
    ${CEF_BUNDLE_FILES} ${CEF_RESOURCE_FILES} "${CEF_BUNDLE_DIR}"
  COMMAND "${CMAKE_COMMAND}" -E make_directory "${CEF_BUNDLE_DIR}/locales"
  COMMAND "${CMAKE_COMMAND}" -E copy_directory
    "${CEF_RESOURCE_DIR}/locales" "${CEF_BUNDLE_DIR}/locales"
  COMMAND "${CMAKE_COMMAND}" -E copy_if_different
    "${CEF_ROOT}/LICENSE.txt" "${CEF_BUNDLE_DIR}/CEF-LICENSE.txt"
  COMMAND "${CMAKE_COMMAND}" -E copy_if_different
    "${CEF_ROOT}/CREDITS.html" "${CEF_BUNDLE_DIR}/CEF-CREDITS.html"
  COMMAND "${CMAKE_COMMAND}" -E copy_if_different
    "${CEF_LAUNCHER}" "${CEF_BUNDLE_DIR}/${BINARY_NAME}.exe"
  DEPENDS ${BINARY_NAME} "${CEF_LAUNCHER}" VERBATIM)
install(FILES ${CEF_BUNDLE_FILES} ${CEF_RESOURCE_FILES}
  DESTINATION "${CMAKE_INSTALL_PREFIX}" COMPONENT Runtime)
install(DIRECTORY "${CEF_RESOURCE_DIR}/locales"
  DESTINATION "${CMAKE_INSTALL_PREFIX}" COMPONENT Runtime)
install(FILES "${CEF_ROOT}/LICENSE.txt" DESTINATION "${CMAKE_INSTALL_PREFIX}"
  RENAME "CEF-LICENSE.txt" COMPONENT Runtime)
install(FILES "${CEF_ROOT}/CREDITS.html" DESTINATION "${CMAKE_INSTALL_PREFIX}"
  RENAME "CEF-CREDITS.html" COMPONENT Runtime)
install(FILES "${CEF_LAUNCHER}"
  DESTINATION "${CMAKE_INSTALL_PREFIX}" RENAME "${BINARY_NAME}.exe" COMPONENT Runtime)
