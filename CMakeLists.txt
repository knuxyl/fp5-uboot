cmake_minimum_required(VERSION 3.20)
project(fairphone5-uboot LANGUAGES NONE)

option(UBOOT_RELEASE "Download the latest U-Boot release instead of cloning main" OFF)

set(PROJECT_ROOT "${CMAKE_CURRENT_SOURCE_DIR}")
set(BUILD_ROOT "${CMAKE_CURRENT_BINARY_DIR}")

# Single owner of the default embedded Android paths; build.sh passes no
# -DFP5_*_IMAGE values when -b, -v and -d are omitted.
set(FP5_BOOT_IMAGE "${PROJECT_ROOT}/android/boot_b.img" CACHE FILEPATH "Android boot image to embed (default: android/boot_b.img)")
set(FP5_VENDOR_BOOT_IMAGE "${PROJECT_ROOT}/android/vendor_boot_b.img" CACHE FILEPATH "Android vendor_boot image to embed (default: android/vendor_boot_b.img)")
set(FP5_DTBO_IMAGE "${PROJECT_ROOT}/android/dtbo_b.img" CACHE FILEPATH "Android dtbo image to embed (default: android/dtbo_b.img)")
set(FP5_LOADING_IMAGE "" CACHE FILEPATH "Loading image (PNG, BMP or SVG); default: media/loading.png, then .bmp, then .svg")
set(FP5_FASTBOOT_IMAGE "" CACHE FILEPATH "Fastboot image (PNG, BMP or SVG); default: media/fastboot.png, then .bmp, then .svg")
set(FP5_SPLASH_IMAGE "" CACHE FILEPATH "Splash image (PNG, BMP or SVG); default: media/splash.png, then .bmp, then .svg")
set(FP5_JOBS "" CACHE STRING "Parallel build jobs (default: processor count)")
set(FP5_CROSS_COMPILE "aarch64-unknown-linux-gnu-" CACHE STRING "Cross-compiler prefix for U-Boot")
set(FP5_BUILD_SH "${PROJECT_ROOT}/build.sh")

find_program(FP5_SH_EXECUTABLE sh REQUIRED)

include(ProcessorCount)
if(NOT FP5_JOBS)
    ProcessorCount(FP5_JOBS)
    if(FP5_JOBS EQUAL 0)
        set(FP5_JOBS 4)
    endif()
endif()

function(fp5_abs_path out_var path)
    if(IS_ABSOLUTE "${path}")
        set(${out_var} "${path}" PARENT_SCOPE)
    else()
        get_filename_component(_abs "${path}" ABSOLUTE BASE_DIR "${CMAKE_CURRENT_SOURCE_DIR}")
        set(${out_var} "${_abs}" PARENT_SCOPE)
    endif()
endfunction()

# --- embedded Android payload validation -----------------------------------
# Every build embeds the three Android images from android/ as a complete set;
# explicit -DFP5_*_IMAGE paths can replace them with another complete set.
set(FP5_EMBED_SET 0)
foreach(_var IN ITEMS FP5_BOOT_IMAGE FP5_VENDOR_BOOT_IMAGE FP5_DTBO_IMAGE)
    if(${_var})
        math(EXPR FP5_EMBED_SET "${FP5_EMBED_SET} + 1")
        fp5_abs_path(_abs "${${_var}}")
        set(${_var} "${_abs}")
        if(NOT EXISTS "${_abs}" OR IS_DIRECTORY "${_abs}")
            message(FATAL_ERROR "${_var} does not exist or is a directory: ${_abs}")
        endif()
    endif()
endforeach()
if(NOT FP5_EMBED_SET EQUAL 3)
    set(FP5_EMBED_GIVEN "")
    set(FP5_EMBED_MISSING "")
    if(FP5_BOOT_IMAGE)
        string(APPEND FP5_EMBED_GIVEN " --boot")
    else()
        string(APPEND FP5_EMBED_MISSING " --boot")
    endif()
    if(FP5_VENDOR_BOOT_IMAGE)
        string(APPEND FP5_EMBED_GIVEN " --vendor")
    else()
        string(APPEND FP5_EMBED_MISSING " --vendor")
    endif()
    if(FP5_DTBO_IMAGE)
        string(APPEND FP5_EMBED_GIVEN " --dtbo")
    else()
        string(APPEND FP5_EMBED_MISSING " --dtbo")
    endif()
    message(FATAL_ERROR "Android partition images must be given as a complete set (--boot boot, --vendor vendor_boot and --dtbo dtbo together): given${FP5_EMBED_GIVEN}; missing${FP5_EMBED_MISSING}. The three images in android/ are embedded by default.")
endif()
file(READ "${FP5_BOOT_IMAGE}" _boot_magic LIMIT 8)
if(NOT _boot_magic MATCHES "^ANDROID!")
    message(FATAL_ERROR "${FP5_BOOT_IMAGE} is not an Android boot image (missing ANDROID! magic)")
endif()
file(READ "${FP5_VENDOR_BOOT_IMAGE}" _vendor_magic LIMIT 8)
if(NOT _vendor_magic MATCHES "^VNDRBOOT")
    message(FATAL_ERROR "${FP5_VENDOR_BOOT_IMAGE} is not a vendor boot image (missing VNDRBOOT magic)")
endif()
file(READ "${FP5_DTBO_IMAGE}" _dtbo_magic HEX LIMIT 4)
string(TOLOWER "${_dtbo_magic}" _dtbo_magic)
if(NOT _dtbo_magic STREQUAL "d7b7ab1e")
    message(FATAL_ERROR "${FP5_DTBO_IMAGE} is not a DTBO image (magic is not d7b7ab1e)")
endif()

# --- prepare the three screen images --------------------------------------
# CLI paths override media/.  Without an explicit path, look in media/ for a
# PNG first, a BMP second and an SVG third.  A BMP that already passes the
# validator in build.sh (1224x2700, 24 bpp, uncompressed BMP3) is used as-is;
# other inputs are converted with ImageMagick by build.sh.
set(FP5_LOADING_GZ "")
set(FP5_SPLASH_GZ "")
set(FP5_FASTBOOT_GZ "")
# ImageMagick's SVG delegate can fall back to inkscape when several SVG
# conversions run at once; chain the three screen outputs so conversions are
# serialized.
set(_prev_bmp "")
foreach(_slot IN ITEMS loading fastboot splash)
    if(_slot STREQUAL "loading")
        set(_var FP5_LOADING_IMAGE)
        set(_gz_var FP5_LOADING_GZ)
    elseif(_slot STREQUAL "fastboot")
        set(_var FP5_FASTBOOT_IMAGE)
        set(_gz_var FP5_FASTBOOT_GZ)
    else()
        set(_var FP5_SPLASH_IMAGE)
        set(_gz_var FP5_SPLASH_GZ)
    endif()

    set(_input "")
    if(${_var})
        fp5_abs_path(_input "${${_var}}")
        set(${_var} "${_input}")
    else()
        if(EXISTS "${PROJECT_ROOT}/media/${_slot}.png")
            set(_input "${PROJECT_ROOT}/media/${_slot}.png")
        elseif(EXISTS "${PROJECT_ROOT}/media/${_slot}.bmp")
            set(_input "${PROJECT_ROOT}/media/${_slot}.bmp")
        elseif(EXISTS "${PROJECT_ROOT}/media/${_slot}.svg")
            set(_input "${PROJECT_ROOT}/media/${_slot}.svg")
        else()
            message(FATAL_ERROR "No ${_slot} image found. Give -D${_var}=FILE or add media/${_slot}.png, media/${_slot}.bmp or media/${_slot}.svg.")
        endif()
    endif()
    if(NOT EXISTS "${_input}" OR IS_DIRECTORY "${_input}")
        message(FATAL_ERROR "${_var} does not exist or is a directory: ${_input}")
    endif()

    execute_process(
        COMMAND "${FP5_SH_EXECUTABLE}" "${FP5_BUILD_SH}" __image_kind "${_input}"
        RESULT_VARIABLE _kind_rc
        OUTPUT_VARIABLE _kind
        OUTPUT_STRIP_TRAILING_WHITESPACE
        ERROR_VARIABLE _kind_err)
    if(NOT _kind_rc EQUAL 0)
        message(FATAL_ERROR "${_slot} image is not a PNG, BMP or SVG file: ${_input}\n${_kind_err}")
    endif()
    set(_needs_convert FALSE)
    if(_kind STREQUAL "PNG" OR _kind STREQUAL "SVG")
        set(_needs_convert TRUE)
    elseif(_kind STREQUAL "BMP")
        # BMP input: keep it only when it already meets the strict BMP3 format.
        execute_process(
            COMMAND "${FP5_SH_EXECUTABLE}" "${FP5_BUILD_SH}" __check_bmp "${_input}"
            RESULT_VARIABLE _bmp_ok OUTPUT_QUIET ERROR_QUIET)
        if(NOT _bmp_ok EQUAL 0)
            set(_needs_convert TRUE)
        endif()
    else()
        message(FATAL_ERROR "${_slot} image has an unknown format: ${_input}")
    endif()

    if(_needs_convert)
        execute_process(
            COMMAND "${FP5_SH_EXECUTABLE}" "${FP5_BUILD_SH}" __check_imagemagick
            RESULT_VARIABLE _im_rc
            OUTPUT_QUIET
            ERROR_VARIABLE _im_err)
        if(NOT _im_rc EQUAL 0)
            message(FATAL_ERROR "ImageMagick (magick or convert) is required to convert ${_slot} image: ${_input}\n${_im_err}")
        endif()
    endif()

    set(_bmp "${BUILD_ROOT}/${_slot}.bmp")
    set(_gz "${_bmp}.gz")
    set(_screen_deps "${_input}" "${FP5_BUILD_SH}")
    if(_prev_bmp)
        list(APPEND _screen_deps "${_prev_bmp}")
    endif()
    if(_needs_convert)
        add_custom_command(
            OUTPUT "${_bmp}"
            COMMAND "${FP5_SH_EXECUTABLE}" "${FP5_BUILD_SH}" __convert_image "${_input}" "${_bmp}"
            DEPENDS ${_screen_deps}
            COMMENT "Converting ${_slot} image to 1224x2700 24-bit BMP"
            VERBATIM)
    else()
        add_custom_command(
            OUTPUT "${_bmp}"
            COMMAND "${CMAKE_COMMAND}" -E copy_if_different "${_input}" "${_bmp}"
            DEPENDS ${_screen_deps}
            COMMENT "Copying ${_slot} image"
            VERBATIM)
    endif()
    set(_prev_bmp "${_bmp}")
    add_custom_command(
        OUTPUT "${_gz}"
        COMMAND "${FP5_SH_EXECUTABLE}" "${FP5_BUILD_SH}" __check_bmp "${_bmp}"
        COMMAND "${FP5_SH_EXECUTABLE}" "${FP5_BUILD_SH}" __gzip_image "${_bmp}" "${_gz}"
        DEPENDS "${_bmp}" "${FP5_BUILD_SH}"
        COMMENT "Checking and compressing ${_slot} image"
        VERBATIM)
    set(${_gz_var} "${_gz}")
endforeach()

include("${CMAKE_CURRENT_SOURCE_DIR}/cmake/u-boot.cmake")

# --- pack the flashable Android boot image ---------------------------------
set(FP5_OUTPUT_IMAGE "${BUILD_ROOT}/u-boot-fp5-boot.img")
set(FP5_PACK_COMMAND
    "${FP5_SH_EXECUTABLE}" "${FP5_BUILD_SH}" __pack_image
    "${UBOOT_OBJ_DIR}/u-boot-nodtb.bin" "${UBOOT_OBJ_DIR}/u-boot.dtb"
    "${FP5_OUTPUT_IMAGE}" "${FP5_LOADING_GZ}" "${FP5_SPLASH_GZ}" "${FP5_FASTBOOT_GZ}"
    "${FP5_BOOT_IMAGE}" "${FP5_VENDOR_BOOT_IMAGE}" "${FP5_DTBO_IMAGE}")
set(FP5_PACK_DEPS
    "${UBOOT_OBJ_DIR}/u-boot-nodtb.bin" "${UBOOT_OBJ_DIR}/u-boot.dtb"
    "${FP5_LOADING_GZ}" "${FP5_SPLASH_GZ}" "${FP5_FASTBOOT_GZ}"
    "${FP5_BOOT_IMAGE}" "${FP5_VENDOR_BOOT_IMAGE}" "${FP5_DTBO_IMAGE}"
    "${FP5_BUILD_SH}")
add_custom_command(
    OUTPUT "${FP5_OUTPUT_IMAGE}"
    COMMAND ${FP5_PACK_COMMAND}
    COMMAND "${FP5_SH_EXECUTABLE}" "${FP5_BUILD_SH}" __check_image "${FP5_OUTPUT_IMAGE}"
    DEPENDS ${FP5_PACK_DEPS}
    COMMENT "Packing ${FP5_OUTPUT_IMAGE}"
    VERBATIM)
add_custom_target(fp5-image ALL DEPENDS "${FP5_OUTPUT_IMAGE}")
