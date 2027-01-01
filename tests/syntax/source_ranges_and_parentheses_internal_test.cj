/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.syntax

import std.ast.{Token, TokenKind, Tokens}
import std.unittest.*
import std.unittest.testmacro.*

@Test
class SourceRangesAndParenthesesInternalTest {
    @TestCase
    func unaryExprAdvancesOperandOffset(): Unit {
        let parsed = parseText("-x")
        let unary = (parsed.node.getOrThrow() as UnaryExpr).getOrThrow()
        @Expect(unary.getOperatorPos().beginColumn, 1)
        @Expect(unary.getOperatorPos().endColumn, 2)
        @Expect(unary.operand.nodePos.beginColumn, 2)
        @Expect(unary.operand.nodePos.endColumn, 3)

        let spaced = parseText("- x")
        let spacedUnary = (spaced.node.getOrThrow() as UnaryExpr).getOrThrow()
        @Expect(spacedUnary.getOperatorPos().beginColumn, 1)
        @Expect(spacedUnary.getOperatorPos().endColumn, 2)
        @Expect(spacedUnary.operand.nodePos.beginColumn, 3)
        @Expect(spacedUnary.operand.nodePos.endColumn, 4)
    }

    @TestCase
    func symbolRefPreservesThisAndSuper(): Unit {
        let thisNode = (parseText("this").node.getOrThrow() as SymbolRef).getOrThrow()
        @Expect(thisNode.name, "this")
        @Expect(thisNode.getIdentifierPos().beginLine, 1)
        @Expect(thisNode.getIdentifierPos().beginColumn, 1)
        @Expect(thisNode.getIdentifierPos().endColumn, 5)

        let superNode = (parseText("super").node.getOrThrow() as SymbolRef).getOrThrow()
        @Expect(superNode.name, "super")
        @Expect(superNode.getIdentifierPos().beginLine, 1)
        @Expect(superNode.getIdentifierPos().beginColumn, 1)
        @Expect(superNode.getIdentifierPos().endColumn, 6)
    }

    @TestCase
    func tripleSingleQuotedStringSetsIsSingleQuote(): Unit {
        let single = (parseText("'''\nhello\n'''").node.getOrThrow() as LitConstStrExpr).getOrThrow()
        @Expect(single.isSingleQuote, true)

        let double = (parseText("\"\"\"\nhello\n\"\"\"").node.getOrThrow() as LitConstStrExpr).getOrThrow()
        @Expect(double.isSingleQuote, false)
    }

    @TestCase
    func parseTokensRefreshFalsePreservesFileID(): Unit {
        let tok = Token(TokenKind.IDENTIFIER, "x").addPosition(7, 3, 5)
        let res = parseTokens(Tokens([tok]), refreshPos: false)
        let node = res.node.getOrThrow()
        let out = node.toTokens()
        @Expect(out.size, 1)
        @Expect(out[0].pos.fileID, 7u32)
        @Expect(out[0].pos.line, 3i32)
        @Expect(out[0].pos.column, 5i32)

        let refreshed = parseTokens(Tokens([tok]), refreshPos: true).node.getOrThrow().toTokens()
        @Expect(refreshed.size, 1)
        @Expect(refreshed[0].pos.fileID, 0u32)
        @Expect(refreshed[0].pos.line, 1i32)
        @Expect(refreshed[0].pos.column, 1i32)
    }

    @TestCase
    func unicodeIdentifierRangeUsesRuneWidth(): Unit {
        let sym = (parseText("名").node.getOrThrow() as SymbolRef).getOrThrow()
        let symRange = sym.getIdentifierPos()
        @Expect(symRange.beginColumn, 1)
        @Expect(symRange.endColumn, 2)
        @Expect(symRange.endColumn, sym.nodePos.endColumn)

        let cls = (parseText("class 名 {}").node.getOrThrow() as ClassDecl).getOrThrow()
        let clsRange = cls.getIdentifierPos()
        @Expect(clsRange.endColumn - clsRange.beginColumn, 1)

        let fnDecl = (parseText("func 变量() {}").node.getOrThrow() as FuncDecl).getOrThrow()
        let fnRange = fnDecl.getIdentifierPos()
        @Expect(fnRange.endColumn - fnRange.beginColumn, 2)

        let alias = (parseText("type 别 = Int64").node.getOrThrow() as TypeAlias).getOrThrow()
        let aliasRange = alias.getIdentifierPos()
        @Expect(aliasRange.endColumn - aliasRange.beginColumn, 1)

        let impAlias = ImportAlias(["甲"], "乙", "丙")
        @Expect(impAlias.getPrefixesPos()[0].endColumn - impAlias.getPrefixesPos()[0].beginColumn, 1)
        @Expect(impAlias.getIdentifierPos().endColumn - impAlias.getIdentifierPos().beginColumn, 1)
        @Expect(impAlias.getAliasNamePos().endColumn - impAlias.getAliasNamePos().beginColumn, 1)

        let impSingle = ImportSingle(["甲"], "乙")
        @Expect(impSingle.getIdentifierPos().endColumn - impSingle.getIdentifierPos().beginColumn, 1)

        let pkg = PackageHeader(None, false, ["甲", "乙"])
        let pkgIds = pkg.getPackageIdentifiersPos()
        @Expect(pkgIds.size, 2)
        @Expect(pkgIds[0].endColumn - pkgIds[0].beginColumn, 1)
        @Expect(pkgIds[1].endColumn - pkgIds[1].beginColumn, 1)

        let param = (parseText("func f(名: Int64) {}").node.getOrThrow() as FuncDecl).getOrThrow()
        let p = (param.params.params[0] as FuncParam).getOrThrow()
        @Expect(p.getIdentifierPos().endColumn - p.getIdentifierPos().beginColumn, 1)

        let tupleTy = (parseText("let t: (名: Int64, 乙: Int64) = (1, 2)").node.getOrThrow() as VarDecl).getOrThrow()
        let tt = (tupleTy.tyAnnotation.getOrThrow() as TupleType).getOrThrow()
        let labels = tt.getLabelsPos()
        @Expect(labels.size, 2)
        @Expect(labels[0].endColumn - labels[0].beginColumn, 1)
        @Expect(labels[1].endColumn - labels[1].beginColumn, 1)
    }

    @TestCase
    func unaryMemberAccessSubscriptParenthesizeLowerPrecedence(): Unit {
        let x = SymbolRef("x", [])
        let y = SymbolRef("y", [])
        let z = SymbolRef("z", [])
        let i = SymbolRef("i", [])
        let sum = BinaryExpr(x, BinaryOpKind.Add, y)

        let negSum = UnaryExpr(UnaryOpKind.Sub, sum)
        @Expect(negSum.toString(), "-(x + y)")
        @Expect(parseText(negSum.toString()).node.getOrThrow() is UnaryExpr, true)

        let doubleNeg = UnaryExpr(UnaryOpKind.Sub, UnaryExpr(UnaryOpKind.Sub, x))
        @Expect(doubleNeg.toString(), "-(-x)")
        @Expect(parseText(doubleNeg.toString()).node.getOrThrow() is UnaryExpr, true)

        let negAtom = UnaryExpr(UnaryOpKind.Sub, x)
        @Expect(negAtom.toString(), "-x")

        let memberSum = MemberAccess(sum, z)
        @Expect(memberSum.toString(), "(x + y).z")
        @Expect(parseText(memberSum.toString()).node.getOrThrow() is MemberAccess, true)

        let memberNeg = MemberAccess(negAtom, z)
        @Expect(memberNeg.toString(), "(-x).z")
        @Expect(parseText(memberNeg.toString()).node.getOrThrow() is MemberAccess, true)

        let memberAtom = MemberAccess(x, z)
        @Expect(memberAtom.toString(), "x.z")

        let subSum = SubscriptExpr(sum, [i])
        @Expect(subSum.toString(), "(x + y)[i]")
        @Expect(parseText(subSum.toString()).node.getOrThrow() is SubscriptExpr, true)

        let subNeg = SubscriptExpr(negAtom, [i])
        @Expect(subNeg.toString(), "(-x)[i]")
        @Expect(parseText(subNeg.toString()).node.getOrThrow() is SubscriptExpr, true)

        let subAtom = SubscriptExpr(x, [i])
        @Expect(subAtom.toString(), "x[i]")
    }
}
