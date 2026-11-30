# Project-level configuration.
cmake_minimum_required(VERSION 3.22)
project(watch_app LANGUAGES CXX)

# The name of the executable created for the application. Change this to change
# the on-disk name of your application.
set(BINARY_NAME "Zangetsu")

# Explicitly opt in to modern CMake behaviors to avoid warnings with recent
# versions of CMake.
cmake_policy(VERSION 3.14...3.25)

# Define build configuration option.
get_property(IS_MULTICONFIG GLOBAL PROPERTY GENERATOR_IS_MULTI_CONFIG)
if(IS_MULTICONFIG)
  set(CMAKE_CONFIGURATION_TYPES "Debug;Profile;Release"
    CACHE STRING "" FORCE)
else()
  if(NOT CMAKE_BUILD_TYPE AND NOT CMAKE_CONFIGURATION_TYPES)
    set(CMAKE_BUILD_TYPE "Debug" CACHE
      STRING "Flutter build mode" FORCE)
    set_property(CACHE CMAKE_BUILD_TYPE PROPERTY STRINGS
      "Debug" "Profile" "Release")
  endif()
endif()
# Define settings for the Profile build mode.
set(CMAKE_EXE_LINKER_FLAGS_PROFILE "${CMAKE_EXE_LINKER_FLAGS_RELEASE}")
set(CMAKE_SHARED_LINKER_FLAGS_PROFILE "${CMAKE_SHARED_LINKER_FLAGS_RELEASE}")
set(CMAKE_C_FLAGS_PROFILE "${CMAKE_C_FLAGS_RELEASE}")
set(CMAKE_CXX_FLAGS_PROFILE "${CMAKE_CXX_FLAGS_RELEASE}")

# Use Unicode for all projects.
add_definitions(-DUNICODE -D_UNICODE)

# Compilation settings that should be applied to most targets.
#
# Be cautious about adding new options here, as plugins use this function by
# default. In most cases, you should add new options to specific targets instead
# of modifying this function.
function(APPLY_STANDARD_SETTINGS TARGET)
  target_compile_features(${TARGET} PUBLIC cxx_std_17)
  target_compile_options(${TARGET} PRIVATE /W4 /WX /wd"4100")
  target_compile_options(${TARGET} PRIVATE /EHsc)
  target_compile_definitions(${TARGET} PRIVATE "_HAS_EXCEPTIONS=0")
  target_compile_definitions(${TARGET} PRIVATE "$<$<CONFIG:Debug>:_DEBUG>")
endfunction()

# Flutter library and tool build rules.
set(FLUTTER_MANAGED_DIR "${CMAKE_CURRENT_SOURCE_DIR}/flutter")
add_subdirectory(${FLUTTER_MANAGED_DIR})

# Discord's own SDK is copied in locally (it is not public source). With it,
# Discord status uses the SDK like the phone app; without it the app builds and
# works the same, using its own Discord connection.
set(ZANGETSU_DISCORD_SDK_DIR "${CMAKE_CURRENT_SOURCE_DIR}/discord-sdk"
  CACHE PATH "Discord Social SDK files for x64 Windows")
set(ZANGETSU_DISCORD_SDK_DLL_SHA256
  "0688b44b738148cb0df9beca00a64f2b8b351f87a7af39035bc378008df34f0d")
set(ZANGETSU_DISCORD_SDK_LIB_SHA256
  "6c0c2e2f1fc568a39378b5c7e4f43dfb512c286644f794686a8c8a3e38bd5cc2")
if(EXISTS "${ZANGETSU_DISCORD_SDK_DIR}/discordpp.h"
    AND EXISTS "${ZANGETSU_DISCORD_SDK_DIR}/cdiscord.h"
    AND EXISTS "${ZANGETSU_DISCORD_SDK_DIR}/discord_partner_sdk.lib"
    AND EXISTS "${ZANGETSU_DISCORD_SDK_DIR}/discord_partner_sdk.dll")
  file(SHA256 "${ZANGETSU_DISCORD_SDK_DIR}/discord_partner_sdk.dll"
    discord_sdk_dll_hash)
  file(SHA256 "${ZANGETSU_DISCORD_SDK_DIR}/discord_partner_sdk.lib"
    discord_sdk_lib_hash)
  if(NOT discord_sdk_dll_hash STREQUAL ZANGETSU_DISCORD_SDK_DLL_SHA256
      OR NOT discord_sdk_lib_hash STREQUAL ZANGETSU_DISCORD_SDK_LIB_SHA256)
    message(FATAL_ERROR "Discord SDK files do not match the pinned checksums")
  endif()
  set(ZANGETSU_HAS_DISCORD_SDK ON)
else()
  set(ZANGETSU_HAS_DISCORD_SDK OFF)
  message(STATUS "Discord SDK not staged: Discord status uses the app's own connection")
endif()

# Application build; see runner/CMakeLists.txt.
add_subdirectory("runner")


# Generated plugin build rules, which manage building the plugins and adding
# them to the application.
include(flutter/generated_plugins.cmake)

# Prefer the actual package-cache include paths over longer generated symlinks.
# Some Windows compilers cannot open headers through paths over MAX_PATH.
file(READ "${CMAKE_CURRENT_SOURCE_DIR}/../.flutter-plugins-dependencies" plugin_metadata)
string(JSON windows_plugin_count LENGTH "${plugin_metadata}" plugins windows)
if(windows_plugin_count GREATER 0)
  math(EXPR windows_plugin_last "${windows_plugin_count} - 1")
  foreach(plugin_index RANGE ${windows_plugin_last})
    string(JSON plugin_cache_path GET "${plugin_metadata}" plugins windows ${plugin_index} path)
    if(IS_DIRECTORY "${plugin_cache_path}/windows/include")
      target_include_directories(${BINARY_NAME} BEFORE PRIVATE "${plugin_cache_path}/windows/include")
    endif()
  endforeach()
endif()

# === Installation ===
# Support files are copied into place next to the executable, so that it can
# run in place. This is done instead of making a separate bundle (as on Linux)
# so that building and running from within Visual Studio will work.
set(BUILD_BUNDLE_DIR "$<TARGET_FILE_DIR:${BINARY_NAME}>")
# Make the "install" step default, as it's required to run.
set(CMAKE_VS_INCLUDE_INSTALL_TO_DEFAULT_BUILD 1)
if(CMAKE_INSTALL_PREFIX_INITIALIZED_TO_DEFAULT)
  set(CMAKE_INSTALL_PREFIX "${BUILD_BUNDLE_DIR}" CACHE PATH "..." FORCE)
endif()

set(INSTALL_BUNDLE_DATA_DIR "${CMAKE_INSTALL_PREFIX}/data")
set(INSTALL_BUNDLE_LIB_DIR "${CMAKE_INSTALL_PREFIX}")

install(TARGETS ${BINARY_NAME} RUNTIME DESTINATION "${CMAKE_INSTALL_PREFIX}"
  COMPONENT Runtime)

install(FILES "${FLUTTER_ICU_DATA_FILE}" DESTINATION "${INSTALL_BUNDLE_DATA_DIR}"
  COMPONENT Runtime)

install(FILES "${FLUTTER_LIBRARY}" DESTINATION "${INSTALL_BUNDLE_LIB_DIR}"
  COMPONENT Runtime)

if(ZANGETSU_HAS_DISCORD_SDK)
  install(FILES "${ZANGETSU_DISCORD_SDK_DIR}/discord_partner_sdk.dll"
    DESTINATION "${INSTALL_BUNDLE_LIB_DIR}"
    COMPONENT Runtime)
endif()

if(PLUGIN_BUNDLED_LIBRARIES)
  install(FILES "${PLUGIN_BUNDLED_LIBRARIES}"
    DESTINATION "${INSTALL_BUNDLE_LIB_DIR}"
    COMPONENT Runtime)
endif()

# Copy the native assets provided by the build.dart from all packages.
set(NATIVE_ASSETS_DIR "${PROJECT_BUILD_DIR}native_assets/windows/")
install(DIRECTORY "${NATIVE_ASSETS_DIR}"
   DESTINATION "${INSTALL_BUNDLE_LIB_DIR}"
   COMPONENT Runtime)

# Fully re-copy the assets directory on each build to avoid having stale files
# from a previous install.
set(FLUTTER_ASSET_DIR_NAME "flutter_assets")
install(CODE "
  file(REMOVE_RECURSE \"${INSTALL_BUNDLE_DATA_DIR}/${FLUTTER_ASSET_DIR_NAME}\")
  " COMPONENT Runtime)
install(DIRECTORY "${PROJECT_BUILD_DIR}/${FLUTTER_ASSET_DIR_NAME}"
  DESTINATION "${INSTALL_BUNDLE_DATA_DIR}" COMPONENT Runtime)

# Install the AOT library on non-Debug builds only.
install(FILES "${AOT_LIBRARY}" DESTINATION "${INSTALL_BUNDLE_DATA_DIR}"
  CONFIGURATIONS Profile;Release
  COMPONENT Runtime)

# A staged engine is copied intact so installed and portable bundles use the
# same relative path. Distribution staging/verification is handled by
# tools/package_ffmpeg.py; never discover an arbitrary FFmpeg from system PATH.
set(ZANGETSU_FFMPEG_DIR "${CMAKE_CURRENT_SOURCE_DIR}/engines/ffmpeg"
  CACHE PATH "Verified portable FFmpeg distribution folder")
option(ZANGETSU_REQUIRE_FFMPEG "Reject packages without the audio merge engine" OFF)
if(EXISTS "${ZANGETSU_FFMPEG_DIR}/distribution.json")
  file(READ "${ZANGETSU_FFMPEG_DIR}/distribution.json" ffmpeg_manifest)
  string(JSON ffmpeg_expected_hash GET "${ffmpeg_manifest}" files "ffmpeg.exe")
  file(SHA256 "${ZANGETSU_FFMPEG_DIR}/ffmpeg.exe" ffmpeg_actual_hash)
  if(NOT ffmpeg_actual_hash STREQUAL ffmpeg_expected_hash)
    message(FATAL_ERROR "Bundled FFmpeg checksum does not match distribution.json")
  endif()
  install(DIRECTORY "${ZANGETSU_FFMPEG_DIR}/"
    DESTINATION "${CMAKE_INSTALL_PREFIX}/engines/ffmpeg" COMPONENT Runtime)
elseif(ZANGETSU_REQUIRE_FFMPEG)
  message(FATAL_ERROR "Stage the verified FFmpeg distribution before packaging")
else()
  message(STATUS "FFmpeg not staged: external-audio download merging unavailable in this build")
endif()
