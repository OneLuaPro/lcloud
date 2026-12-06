# ------------------------------------------------------------------------------
# CMake for lcloud
# ------------------------------------------------------------------------------
# Setup with Visual Studio 17 2022 generator for x64
# ------------------------------------------------------------------------------
# Visual Studio is a multi-configuration generator
# https://stackoverflow.com/questions/24460486/
#
# Basic instructions for out-of-source build (cmd)
# ------------------------------------------------
# mkdir build && cd build
# cmake .. -G "Visual Studio 17 2022" -A x64
# cmake --build . --config Release
# cmake --install . --config Release
#
# Available architectures (-A ...) are: Win32, x64, ARM, ARM64
#
# Note: lcloud is pure Lua and does not comprise any files to be compiled and
# linked (just files to be installed properly), so the mention of
# architecture or config is somewhat arbitrary.
#
# The documentation is generated with LDoc during the build (option
# LCLOUD_BUILD_DOC, default ON) and installed along with README and LICENSE.
# Without ldoc it is skipped with a warning; switch it off with
# cmake .. -G "Visual Studio 17 2022" -A x64 -DLCLOUD_BUILD_DOC=OFF

# ------------------------------------------------------------------------------
# General definitions
cmake_minimum_required(VERSION 3.23 FATAL_ERROR)

# ------------------------------------------------------------------------------
# find liblua installation and version info
if(NOT LUA_HINTS)
  if(WIN32)
    set(LUA_HINTS "c:/Apps")
  endif()
endif()
find_package(liblua REQUIRED HINTS ${LUA_HINTS})
if(liblua_FOUND)
  message(STATUS "liblua version        : ${liblua_VERSION}")
  message(STATUS "liblua install prefix : ${LIBLUA_INSTALLDIR}")
  message(STATUS "liblua include dir    : ${LIBLUA_INCLUDEDIR}")
  message(STATUS "liblua lib dir        : ${LIBLUA_LIBDIR}")
else()
  message(FATAL_ERROR "Unable to find liblua version ${liblua_VERSION}.")
endif()
# Note: liblua_VERSION is set by find_package() directly. LIBLUA_INSTALLDIR,
# LIBLUA_INCLUDEDIR and LIBLUA_LIBDIR are set by libluaConfigVersion.cmake in
# <prefix>/share/cmake/liblua.

# ------------------------------------------------------------------------------
# Installation prefix directory - automatically set from find_package()
# Needs to be defined before project definition statement
if(NOT CMAKE_INSTALL_PREFIX)
  set(CMAKE_INSTALL_PREFIX ${LIBLUA_INSTALLDIR})
endif()

# ------------------------------------------------------------------------------
# Project definition
project(lcloud LANGUAGES NONE)

# ------------------------------------------------------------------------------
# Other settings
set(CMAKE_VERBOSE_MAKEFILE OFF)
# lcloud has nothing to compile (LANGUAGES NONE, no compiler needed); the
# build only generates the documentation

# ------------------------------------------------------------------------------
# Setup GNU-alike installation directories
# without a language CMake knows no architecture, and GNUInstallDirs would
# warn about the library directory; lcloud installs no libraries
if(NOT DEFINED CMAKE_INSTALL_LIBDIR)
  set(CMAKE_INSTALL_LIBDIR lib)
endif()
include(GNUInstallDirs)
set(INSTALL_DOCDIR
  ${CMAKE_INSTALL_DOCDIR} CACHE PATH "Installation directory for documentation")
set(INSTALL_DATAROOTDIR
  ${CMAKE_INSTALL_DATAROOTDIR} CACHE PATH "Installation directory for data")
# Lua-specific installation dirs
set(INSTALL_TOP_LDIR
  ${INSTALL_DATAROOTDIR}/lua/${liblua_VERSION_MAJOR}.${liblua_VERSION_MINOR})

# ------------------------------------------------------------------------------
# Install lcloud module tree (lcloud/init.lua, lcloud/core/, lcloud/backend/,
# ...) with its subdirectories preserved
install(DIRECTORY lua/lcloud
  DESTINATION ${INSTALL_TOP_LDIR}
  FILES_MATCHING PATTERN "*.lua")

# ------------------------------------------------------------------------------
# Install README and LICENSE
install(FILES README.md LICENSE DESTINATION ${INSTALL_DOCDIR})

# ------------------------------------------------------------------------------
# Documentation (LDoc)
# Generated from the LDoc comments in lua/lcloud and from doc/ldoc (manual,
# examples, style) into <build>/doc, installed to <prefix>/share/doc/lcloud.
# Needs ldoc, searched in bin of the install prefix and of the Lua
# installation, then in PATH; skipped with a warning without.
option(LCLOUD_BUILD_DOC "Generate the LDoc documentation" ON)
if(LCLOUD_BUILD_DOC)
  find_program(LDOC_EXECUTABLE NAMES ldoc ldoc.bat
    HINTS "${CMAKE_INSTALL_PREFIX}/bin" "${LIBLUA_INSTALLDIR}/bin")
  if(LDOC_EXECUTABLE)
    message(STATUS "LDoc                  : ${LDOC_EXECUTABLE}")
    set(LCLOUD_DOC_DIR "${PROJECT_BINARY_DIR}/doc")
    file(GLOB_RECURSE LCLOUD_DOC_SOURCES CONFIGURE_DEPENDS
      "${CMAKE_CURRENT_SOURCE_DIR}/lua/lcloud/*.lua"
    )
    file(GLOB LCLOUD_DOC_EXTRA CONFIGURE_DEPENDS
      "${CMAKE_CURRENT_SOURCE_DIR}/doc/ldoc/*.*"
      "${CMAKE_CURRENT_SOURCE_DIR}/doc/ldoc/manual/*.md"
      "${CMAKE_CURRENT_SOURCE_DIR}/doc/ldoc/examples/*.lua"
    )
    list(APPEND LCLOUD_DOC_SOURCES ${LCLOUD_DOC_EXTRA})
    # ldoc reads the configuration, changes to its directory and resolves
    # the paths in it from there; the output directory is absolute
    add_custom_command(
      OUTPUT "${LCLOUD_DOC_DIR}/index.html"
      COMMAND "${LDOC_EXECUTABLE}" --fatalwarnings -c doc/ldoc/config.ld
      -d "${LCLOUD_DOC_DIR}" .
      WORKING_DIRECTORY "${CMAKE_CURRENT_SOURCE_DIR}"
      DEPENDS ${LCLOUD_DOC_SOURCES}
      COMMENT "Generating the lcloud documentation with LDoc..."
      VERBATIM
    )
    add_custom_target(lcloud_doc ALL DEPENDS "${LCLOUD_DOC_DIR}/index.html")
    install(DIRECTORY "${LCLOUD_DOC_DIR}/" DESTINATION ${INSTALL_DOCDIR})
  else()
    message(WARNING "ldoc not found: the lcloud documentation is not generated")
  endif()
endif()
