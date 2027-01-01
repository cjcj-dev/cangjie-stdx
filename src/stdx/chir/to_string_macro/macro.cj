/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

protected macro package stdx.chir.to_string_macro

import std.ast.*

/**
 * Automatically injects `ToString` inheritance and `toString` implementation for enums.
 * @param input Input enum declaration tokens.
 * @return The transformed enum declaration tokens.
 */
public macro CHIREnumToString(input: Tokens): Tokens {
    let enumDecl = (parseDecl(input) as EnumDecl) ?? throw NoneValueException()
    let superTypes = enumDecl.superTypes
    for (superType in superTypes) {
        let refType = (superType as RefType) ?? throw NoneValueException()
        if (refType.identifier.value == "ToString") {
            diagReport(DiagReportLevel.ERROR, superType.toTokens(), "Enum '${enumDecl.identifier.value}' must not inherit from ToString manually; the @CHIREnumToString macro adds this interface.", "")
            return Tokens(Token(TokenKind.ILLEGAL))
        }
    }
    // 1. add super type
    superTypes.add(RefType(quote(ToString)))

    // 2. create match case
    var caseTokens: Tokens = Tokens()
    for (ctor in enumDecl.constructors) {
        let nameStr = ctor.identifier.value.removePrefix("`").removeSuffix("`")
        let ctorName = Token(TokenKind.STRING_LITERAL, nameStr)
        caseTokens += quote(
            case $(ctor.identifier) => $ctorName
        )
    }
    if (enumDecl.ellipsis.kind == TokenKind.ELLIPSIS) {
        let unknownEnumMessage = Token(TokenKind.STRING_LITERAL,
            "Unknown element of enum '" + enumDecl.identifier.value + "'.")
        caseTokens += quote(
            case _ => throw CHIRException($unknownEnumMessage)
        )
    }

    // 3. create func toString
    let toStringFunc = quote(
        /**
         * Performs the public behavior of `toString`.
         * @return The `String` result.
         */
        public func toString(): String {
            match (this) {
                $caseTokens
            }
        }
    )
    let funcDecl = parseDecl(toStringFunc)
    enumDecl.decls.add(funcDecl)
    return enumDecl.toTokens()
}
