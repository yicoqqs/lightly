set(web_playback_preferences "${CMAKE_CURRENT_LIST_DIR}/web_playback_preferences.js")
set(web_playback_preferences_header "${CMAKE_CURRENT_BINARY_DIR}/web_playback_preferences.h")
set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${web_playback_preferences}")
file(READ "${web_playback_preferences}" web_playback_preferences_source)
file(GENERATE OUTPUT "${web_playback_preferences_header}" CONTENT
  "inline constexpr char kWebPlaybackPreferences[] = R\"LIGHTLY_JS(${web_playback_preferences_source})LIGHTLY_JS\";\n")
