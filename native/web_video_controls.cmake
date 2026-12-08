set(web_video_script "${CMAKE_CURRENT_LIST_DIR}/web_video_controls.js")
set(web_video_controls_header "${CMAKE_CURRENT_BINARY_DIR}/web_video_controls.h")
set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${web_video_script}")
file(READ "${web_video_script}" web_video_hex HEX)
string(REGEX REPLACE "(..)" "0x\\1,\n" web_video_bytes "${web_video_hex}")
file(GENERATE OUTPUT "${web_video_controls_header}"
  CONTENT "inline constexpr unsigned char kWebVideoControls[] = {\n${web_video_bytes}};\n")
