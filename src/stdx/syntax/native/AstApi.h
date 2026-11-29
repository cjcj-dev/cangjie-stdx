/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */
#ifndef CANGJIE_AST_API_H
#define CANGJIE_AST_API_H

#include <string>
#if defined(__GNUC__) && !defined(__clang__)
#pragma GCC diagnostic push
#pragma GCC diagnostic ignored "-Weffc++"
#pragma GCC diagnostic ignored "-Wshadow"
#pragma GCC diagnostic ignored "-Wpragmas"
#endif
#include "cangjie/AST/Node.h"
#if defined(__GNUC__) && !defined(__clang__)
#pragma GCC diagnostic pop
#endif

namespace StdxSyntax {
struct ParseRes {
    uint8_t* node;
    uint8_t* eMsg;
};
} // namespace StdxSyntax

#endif /* CANGJIE_AST_API_H */
