cmake_minimum_required(VERSION 3.20)
project(BigFiles VERSION 1.0.0 LANGUAGES CXX OBJCXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_OBJCXX_STANDARD 17)
set(CMAKE_CXX_VISIBILITY_PRESET hidden)
set(CMAKE_OSX_DEPLOYMENT_TARGET "11.0")
set(CMAKE_OSX_ARCHITECTURES "arm64;x86_64")
if(NOT CMAKE_BUILD_TYPE)
    set(CMAKE_BUILD_TYPE Release CACHE STRING "" FORCE)
endif()

# Host plugin interface + Scintilla (read-only; NO host changes)
set(NPP_MACOS_DIR      "${CMAKE_SOURCE_DIR}/../../notepad-plus-plus-macos")
set(NPP_PLUGIN_INCLUDE "${NPP_MACOS_DIR}/src")
set(SCINTILLA_INCLUDE  "${NPP_MACOS_DIR}/scintilla/include")

add_library(BigFiles SHARED src/BigFiles.mm)
target_include_directories(BigFiles PRIVATE ${NPP_PLUGIN_INCLUDE} ${SCINTILLA_INCLUDE})
target_link_libraries(BigFiles PRIVATE "-framework Cocoa")
target_compile_options(BigFiles PRIVATE
    -Wall -Wno-unused-parameter -fvisibility=hidden
    $<$<COMPILE_LANGUAGE:OBJCXX>:-fobjc-arc>)
set_target_properties(BigFiles PROPERTIES PREFIX "" SUFFIX ".dylib")
target_link_options(BigFiles PRIVATE "-Wl,-current_version,${PROJECT_VERSION}")

# Install (real plugins dir). The five toolbar PNGs (+ _dark variants) live at
# the plugin root — the host probes there first for NPPM_ADDTOOLBARICON_FORDARKMODE
# icon hints ("open.png", "back.png", "forward.png", "up.png", "down.png").
set(PLUGIN_INSTALL_DIR "$ENV{HOME}/Library/Application Support/Nextpad++/plugins/BigFiles")
install(TARGETS BigFiles DESTINATION "${PLUGIN_INSTALL_DIR}")
install(FILES
        "${CMAKE_SOURCE_DIR}/open.png"      "${CMAKE_SOURCE_DIR}/open_dark.png"
        "${CMAKE_SOURCE_DIR}/back.png"      "${CMAKE_SOURCE_DIR}/back_dark.png"
        "${CMAKE_SOURCE_DIR}/forward.png"   "${CMAKE_SOURCE_DIR}/forward_dark.png"
        "${CMAKE_SOURCE_DIR}/up.png"        "${CMAKE_SOURCE_DIR}/up_dark.png"
        "${CMAKE_SOURCE_DIR}/down.png"      "${CMAKE_SOURCE_DIR}/down_dark.png"
        DESTINATION "${PLUGIN_INSTALL_DIR}")
