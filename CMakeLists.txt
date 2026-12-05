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
# If the HTML reference was generated beforehand (run "ldoc ." in the
# repository root, output goes to doc/ldoc), it is installed along with the
# other documentation.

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
project(lcloud C)

# ------------------------------------------------------------------------------
# Other settings
set(CMAKE_VERBOSE_MAKEFILE OFF)
# lcloud has nothing to build, only some files to install
set(CMAKE_SKIP_INSTALL_ALL_DEPENDENCY TRUE)

# ------------------------------------------------------------------------------
# Setup GNU-alike installation directories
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
# Install docs: README, LICENSE, design notes and, if present, LDoc output
install(FILES README.md LICENSE DESTINATION ${INSTALL_DOCDIR})
install(DIRECTORY doc/ DESTINATION ${INSTALL_DOCDIR})
