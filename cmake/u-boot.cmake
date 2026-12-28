# U-Boot source acquisition, patch application and build target.

set(UBOOT_REPO_URL "https://github.com/u-boot/u-boot.git" CACHE STRING "U-Boot git repository URL")
set(UBOOT_DEPS_DIR "${PROJECT_ROOT}/deps")
set(UBOOT_ARCHIVE_DIR "${UBOOT_DEPS_DIR}/archive")

find_program(GIT_EXECUTABLE git REQUIRED)
find_program(TAR_EXECUTABLE tar REQUIRED)
find_program(PATCH_EXECUTABLE patch REQUIRED)
find_program(MAKE_EXECUTABLE NAMES gmake make REQUIRED)

if(UBOOT_RELEASE)
    # Find the highest stable release tag (vYYYY.MM, never an -rc tag).
    execute_process(
        COMMAND "${GIT_EXECUTABLE}" ls-remote --tags --refs "${UBOOT_REPO_URL}"
        RESULT_VARIABLE _ls_rc
        OUTPUT_VARIABLE _ls_out
        ERROR_VARIABLE _ls_err)
    set(UBOOT_RELEASE_TAG "")
    if(_ls_rc EQUAL 0)
        string(REPLACE "\n" ";" _ls_lines "${_ls_out}")
        set(_release_tags "")
        foreach(_line IN LISTS _ls_lines)
            if(_line MATCHES "refs/tags/(v[0-9]+\\.[0-9]+)$")
                list(APPEND _release_tags "${CMAKE_MATCH_1}")
            endif()
        endforeach()
        if(_release_tags)
            list(SORT _release_tags COMPARE NATURAL ORDER DESCENDING)
            list(GET _release_tags 0 UBOOT_RELEASE_TAG)
        endif()
    endif()
    if(UBOOT_RELEASE_TAG STREQUAL "")
        # Offline fallback: use the highest release already cached in deps/.
        set(_cached_versions "")
        file(GLOB _cached_dirs LIST_DIRECTORIES true "${UBOOT_DEPS_DIR}/u-boot-*")
        foreach(_entry IN LISTS _cached_dirs)
            if(EXISTS "${_entry}/Makefile")
                get_filename_component(_name "${_entry}" NAME)
                if(_name MATCHES "^u-boot-([0-9]+\\.[0-9]+)$")
                    list(APPEND _cached_versions "${CMAKE_MATCH_1}")
                endif()
            endif()
        endforeach()
        file(GLOB _cached_archives "${UBOOT_ARCHIVE_DIR}/u-boot-*.tar.gz")
        foreach(_entry IN LISTS _cached_archives)
            get_filename_component(_name "${_entry}" NAME)
            if(_name MATCHES "^u-boot-([0-9]+\\.[0-9]+)\\.tar\\.gz$")
                list(APPEND _cached_versions "${CMAKE_MATCH_1}")
            endif()
        endforeach()
        if(_cached_versions)
            list(REMOVE_DUPLICATES _cached_versions)
            list(SORT _cached_versions COMPARE NATURAL ORDER DESCENDING)
            list(GET _cached_versions 0 UBOOT_RELEASE_VERSION)
            set(UBOOT_RELEASE_TAG "v${UBOOT_RELEASE_VERSION}")
            message(WARNING "Cannot list U-Boot tags from ${UBOOT_REPO_URL}; using cached release ${UBOOT_RELEASE_TAG}:\n${_ls_err}")
        elseif(_ls_rc EQUAL 0)
            message(FATAL_ERROR "No stable release tags found in ${UBOOT_REPO_URL}")
        else()
            message(FATAL_ERROR "Cannot list U-Boot release tags from ${UBOOT_REPO_URL} and no cached release exists in ${UBOOT_DEPS_DIR}:\n${_ls_err}")
        endif()
    endif()
    string(REGEX REPLACE "^v" "" UBOOT_RELEASE_VERSION "${UBOOT_RELEASE_TAG}")
    set(UBOOT_ARCHIVE_NAME "u-boot-${UBOOT_RELEASE_VERSION}.tar.gz")
    set(UBOOT_ARCHIVE "${UBOOT_ARCHIVE_DIR}/${UBOOT_ARCHIVE_NAME}")
    set(UBOOT_SOURCE_DIR "${UBOOT_DEPS_DIR}/u-boot-${UBOOT_RELEASE_VERSION}")
    string(REGEX REPLACE "\\.git$" "" _repo_base "${UBOOT_REPO_URL}")
    set(UBOOT_RELEASE_URL "${_repo_base}/archive/refs/tags/${UBOOT_RELEASE_TAG}.tar.gz")

    if(EXISTS "${UBOOT_SOURCE_DIR}/Makefile")
        message(STATUS "Using existing U-Boot ${UBOOT_RELEASE_TAG} source: ${UBOOT_SOURCE_DIR}")
    else()
        if(EXISTS "${UBOOT_SOURCE_DIR}")
            message(FATAL_ERROR "${UBOOT_SOURCE_DIR} exists but is not a U-Boot source tree (no Makefile)")
        endif()
        file(MAKE_DIRECTORY "${UBOOT_ARCHIVE_DIR}")
        set(_archive_size 0)
        if(EXISTS "${UBOOT_ARCHIVE}")
            file(SIZE "${UBOOT_ARCHIVE}" _archive_size)
        endif()
        if(_archive_size EQUAL 0)
            find_program(CURL_EXECUTABLE curl)
            find_program(WGET_EXECUTABLE wget)
            if(CURL_EXECUTABLE)
                execute_process(
                    COMMAND "${CURL_EXECUTABLE}" -fL --retry 3 -o "${UBOOT_ARCHIVE}.part" "${UBOOT_RELEASE_URL}"
                    RESULT_VARIABLE _dl_rc ERROR_VARIABLE _dl_err)
            elseif(WGET_EXECUTABLE)
                execute_process(
                    COMMAND "${WGET_EXECUTABLE}" -O "${UBOOT_ARCHIVE}.part" "${UBOOT_RELEASE_URL}"
                    RESULT_VARIABLE _dl_rc ERROR_VARIABLE _dl_err)
            else()
                message(FATAL_ERROR "curl or wget is required to download the U-Boot release archive")
            endif()
            if(NOT _dl_rc EQUAL 0)
                file(REMOVE "${UBOOT_ARCHIVE}.part")
                message(FATAL_ERROR "Failed to download ${UBOOT_RELEASE_URL}:\n${_dl_err}")
            endif()
            file(RENAME "${UBOOT_ARCHIVE}.part" "${UBOOT_ARCHIVE}")
        else()
            message(STATUS "Using existing U-Boot archive: ${UBOOT_ARCHIVE}")
        endif()

        set(_extract_tmp "${UBOOT_DEPS_DIR}/.u-boot-${UBOOT_RELEASE_VERSION}.extract")
        file(REMOVE_RECURSE "${_extract_tmp}")
        file(MAKE_DIRECTORY "${_extract_tmp}")
        execute_process(
            COMMAND "${TAR_EXECUTABLE}" -xzf "${UBOOT_ARCHIVE}" --strip-components=1 -C "${_extract_tmp}"
            RESULT_VARIABLE _tar_rc ERROR_VARIABLE _tar_err)
        if(NOT _tar_rc EQUAL 0)
            file(REMOVE_RECURSE "${_extract_tmp}")
            message(FATAL_ERROR "Failed to extract ${UBOOT_ARCHIVE}:\n${_tar_err}")
        endif()
        if(NOT EXISTS "${_extract_tmp}/Makefile")
            file(REMOVE_RECURSE "${_extract_tmp}")
            message(FATAL_ERROR "${UBOOT_ARCHIVE} did not extract a U-Boot source tree")
        endif()
        file(RENAME "${_extract_tmp}" "${UBOOT_SOURCE_DIR}")
        message(STATUS "Downloaded and extracted U-Boot ${UBOOT_RELEASE_TAG} into ${UBOOT_SOURCE_DIR}")
    endif()
else()
    set(UBOOT_SOURCE_DIR "${UBOOT_DEPS_DIR}/u-boot-git")
    if(EXISTS "${UBOOT_SOURCE_DIR}")
        if(NOT EXISTS "${UBOOT_SOURCE_DIR}/Makefile")
            message(FATAL_ERROR "${UBOOT_SOURCE_DIR} exists but is not a U-Boot source tree (no Makefile); not cloning over it")
        endif()
        message(STATUS "Using existing U-Boot git source: ${UBOOT_SOURCE_DIR}")
    else()
        file(MAKE_DIRECTORY "${UBOOT_DEPS_DIR}")
        message(STATUS "Cloning latest U-Boot main branch from ${UBOOT_REPO_URL}")
        execute_process(
            COMMAND "${GIT_EXECUTABLE}" clone --depth 1 "${UBOOT_REPO_URL}" "${UBOOT_SOURCE_DIR}"
            RESULT_VARIABLE _clone_rc ERROR_VARIABLE _clone_err)
        if(NOT _clone_rc EQUAL 0)
            file(REMOVE_RECURSE "${UBOOT_SOURCE_DIR}")
            message(FATAL_ERROR "Failed to clone ${UBOOT_REPO_URL}:\n${_clone_err}")
        endif()
    endif()
endif()

if(UBOOT_RELEASE)
    set(UBOOT_PATCH_DIR "${PROJECT_ROOT}/patches/release")
else()
    set(UBOOT_PATCH_DIR "${PROJECT_ROOT}/patches/master")
endif()
if(NOT EXISTS "${UBOOT_PATCH_DIR}")
    message(FATAL_ERROR "Patch directory does not exist: ${UBOOT_PATCH_DIR}")
endif()

# Copy the fetched U-Boot source into build/ and apply the selected patches
# there.  deps/ is never modified.  The stamp avoids re-copying or patching on
# an unchanged reconfigure.
set(UBOOT_STAGE_DIR "${BUILD_ROOT}/uboot-src")
set(UBOOT_OBJ_DIR "${BUILD_ROOT}/uboot")
set(UBOOT_STAGE_STAMP "${BUILD_ROOT}/.uboot-stage")
set(_stage_id "${UBOOT_SOURCE_DIR}|${UBOOT_PATCH_DIR}")
set(_need_stage TRUE)
if(EXISTS "${UBOOT_STAGE_STAMP}" AND EXISTS "${UBOOT_STAGE_DIR}/Makefile")
    file(READ "${UBOOT_STAGE_STAMP}" _previous_stage)
    string(STRIP "${_previous_stage}" _previous_stage)
    if(_previous_stage STREQUAL _stage_id)
        set(_need_stage FALSE)
    endif()
endif()
if(_need_stage)
    message(STATUS "Staging U-Boot source into ${UBOOT_STAGE_DIR}")
    file(REMOVE_RECURSE "${UBOOT_STAGE_DIR}")
    file(MAKE_DIRECTORY "${UBOOT_STAGE_DIR}")
    file(COPY "${UBOOT_SOURCE_DIR}/" DESTINATION "${UBOOT_STAGE_DIR}" PATTERN ".git" EXCLUDE)
    file(GLOB _uboot_patches CONFIGURE_DEPENDS "${UBOOT_PATCH_DIR}/*.patch")
    list(SORT _uboot_patches)
    foreach(_patch IN LISTS _uboot_patches)
        get_filename_component(_patch_name "${_patch}" NAME)
        execute_process(
            COMMAND "${PATCH_EXECUTABLE}" -p1 --batch --forward --no-backup-if-mismatch
                    -d "${UBOOT_STAGE_DIR}" INPUT_FILE "${_patch}"
            RESULT_VARIABLE _patch_rc
            OUTPUT_VARIABLE _patch_out
            ERROR_VARIABLE _patch_err)
        if(NOT _patch_rc EQUAL 0)
            file(REMOVE_RECURSE "${UBOOT_STAGE_DIR}")
            file(REMOVE "${UBOOT_STAGE_STAMP}")
            message(FATAL_ERROR "Failed to apply ${_patch}:\n${_patch_out}\n${_patch_err}")
        endif()
        message(STATUS "Applied U-Boot patch ${_patch_name}")
    endforeach()
    file(WRITE "${UBOOT_STAGE_STAMP}" "${_stage_id}\n")
endif()

# Generated default environment: exact copy of src/fp5.env plus the
# embedded_support marker; every build embeds the android/ image set.
file(MAKE_DIRECTORY "${UBOOT_OBJ_DIR}")
set(FP5_GENERATED_ENV "${UBOOT_OBJ_DIR}/fp5.env")
configure_file("${PROJECT_ROOT}/src/fp5.env" "${FP5_GENERATED_ENV}" COPYONLY)
file(APPEND "${FP5_GENERATED_ENV}" "\nembedded_support=1\n")
set(FP5_ENV_CONFIG "${UBOOT_OBJ_DIR}/fp5-env.config")
file(WRITE "${FP5_ENV_CONFIG}" "CONFIG_ENV_DEFAULT_ENV_TEXT_FILE=\"${FP5_GENERATED_ENV}\"\n")
if(NOT EXISTS "${UBOOT_OBJ_DIR}/src")
    file(CREATE_LINK "${PROJECT_ROOT}/src" "${UBOOT_OBJ_DIR}/src" SYMBOLIC)
endif()

add_custom_command(
    OUTPUT "${UBOOT_OBJ_DIR}/u-boot-nodtb.bin" "${UBOOT_OBJ_DIR}/u-boot.dtb"
    COMMAND "${MAKE_EXECUTABLE}" -C "${UBOOT_STAGE_DIR}" O="${UBOOT_OBJ_DIR}"
            qcm6490_defconfig qcom-phone.config
    COMMAND "${CMAKE_COMMAND}" -E chdir "${UBOOT_OBJ_DIR}"
            sh "${UBOOT_STAGE_DIR}/scripts/kconfig/merge_config.sh" -m .config
            "${PROJECT_ROOT}/src/fp5.config" "${FP5_ENV_CONFIG}"
    COMMAND "${MAKE_EXECUTABLE}" -C "${UBOOT_STAGE_DIR}" O="${UBOOT_OBJ_DIR}" olddefconfig
    COMMAND "${MAKE_EXECUTABLE}" -C "${UBOOT_STAGE_DIR}" O="${UBOOT_OBJ_DIR}"
            -j${FP5_JOBS} CROSS_COMPILE=${FP5_CROSS_COMPILE}
            u-boot-nodtb.bin u-boot.dtb
    COMMAND "${FP5_SH_EXECUTABLE}" "${FP5_BUILD_SH}" __check_uboot_src
            "${UBOOT_STAGE_DIR}"
    COMMAND "${FP5_SH_EXECUTABLE}" "${FP5_BUILD_SH}" __check_env
            "${PROJECT_ROOT}/src/fp5.env"
    COMMAND "${FP5_SH_EXECUTABLE}" "${FP5_BUILD_SH}" __check_config
            "${UBOOT_OBJ_DIR}/.config"
    DEPENDS "${UBOOT_STAGE_STAMP}" "${PROJECT_ROOT}/src/fp5.config"
            "${PROJECT_ROOT}/src/fp5.env" "${FP5_GENERATED_ENV}"
            "${FP5_ENV_CONFIG}" "${FP5_BUILD_SH}"
    WORKING_DIRECTORY "${UBOOT_OBJ_DIR}"
    COMMENT "Configuring and building U-Boot"
    VERBATIM)
add_custom_target(u-boot-build DEPENDS
    "${UBOOT_OBJ_DIR}/u-boot-nodtb.bin" "${UBOOT_OBJ_DIR}/u-boot.dtb")
