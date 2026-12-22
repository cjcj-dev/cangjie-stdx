# Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
#
# This source file is part of the Cangjie project, licensed under Apache-2.0
# with Runtime Library Exception.
#
# See https://cangjie-lang.cn/pages/LICENSE for license information.

# Loaded through CMAKE_USER_MAKE_RULES_OVERRIDE, after Platform/Darwin.cmake. That file enables
# @rpath only if sw_vers reports macOS 10.5 or later, and sw_vers exists only on a macOS host.
set(CMAKE_SHARED_LIBRARY_RUNTIME_C_FLAG "-Wl,-rpath,")
unset(CMAKE_LINK_DEPENDENT_LIBRARY_FILES)
