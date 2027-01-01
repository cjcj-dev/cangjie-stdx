/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.syntax

import std.collection.{ArrayList, HashSet}
import std.sync.Barrier
import std.unittest.*
import std.unittest.testmacro.*

@Test
class NodeIdsPrecedenceOffsetsInternalTest {
    @TestCase
    func concurrentNodeIdsAreUnique(): Unit {
        let threads = 4
        let perThread = 250
        let barrier = Barrier(threads)
        let perThreadIds = Array<ArrayList<UInt64>>(threads, {_ => ArrayList<UInt64>()})
        let futs = ArrayList<Future<Unit>>()
        for (t in 0..threads) {
            let idx = t
            futs.add(spawn {
                barrier.wait()
                for (_ in 0..perThread) {
                    let sym = SymbolRef("x", [])
                    perThreadIds[idx].add(sym.nodeImpl.id)
                }
            })
        }
        for (f in futs) {
            f.get()
        }
        let allIds = HashSet<UInt64>()
        for (list in perThreadIds) {
            for (id in list) {
                @Expect(allIds.add(id), true)
            }
        }
        @Expect(allIds.size, threads * perThread)
    }

    @TestCase
    func getPreChildrenHandlesLeadingTabsAndWhitespaceOnlyTail(): Unit {
        let impl = ParserImpl("")
        let tabNodes = impl.getPreChildren("\t x")
        var tabStr = ""
        for (n in tabNodes) {
            tabStr += n.toString()
        }
        @Expect(tabStr, "\t ")

        let wsOnlyNodes = impl.getPreChildren(" \n  ")
        var wsOnlyStr = ""
        for (n in wsOnlyNodes) {
            wsOnlyStr += n.toString()
        }
        @Expect(wsOnlyStr, " \n  ")
    }

    @TestCase
    func binaryExprParenthesizesByPrecedenceAndAssociativity(): Unit {
        let x = SymbolRef("x", [])
        let y = SymbolRef("y", [])
        let z = SymbolRef("z", [])

        // Mul(Add(x, y), z) -> "(x + y) * z"
        let mulAdd = BinaryExpr(BinaryExpr(x, BinaryOpKind.Add, y), BinaryOpKind.Mul, z)
        @Expect(mulAdd.toString(), "(x + y) * z")

        // Left-associative Add(Add(x, y), z) -> "x + y + z"
        let addAddLeft = BinaryExpr(BinaryExpr(x, BinaryOpKind.Add, y), BinaryOpKind.Add, z)
        @Expect(addAddLeft.toString(), "x + y + z")

        // Left-associative Sub(x, Sub(y, z)) -> "x - (y - z)"
        let subSubRight = BinaryExpr(x, BinaryOpKind.Sub, BinaryExpr(y, BinaryOpKind.Sub, z))
        @Expect(subSubRight.toString(), "x - (y - z)")

        // Right-associative Exp(Exp(x, y), z) -> "(x ** y) ** z"
        let expExpLeft = BinaryExpr(BinaryExpr(x, BinaryOpKind.Exp, y), BinaryOpKind.Exp, z)
        @Expect(expExpLeft.toString(), "(x ** y) ** z")

        // Right-associative Exp(x, Exp(y, z)) -> "x ** y ** z"
        let expExpRight = BinaryExpr(x, BinaryOpKind.Exp, BinaryExpr(y, BinaryOpKind.Exp, z))
        @Expect(expExpRight.toString(), "x ** y ** z")
    }

    @TestCase
    func transListPreservesOffsetPastFilteredForeignModifier(): Unit {
        let builder = SyntaxNodeBuilder()
        let foreignMod = builder.buildNonTerminal(SyntaxNodeKind.Modifier, [builder.buildBasicTerminal(SyntaxNodeKind.ForeignToken)])
        let publicMod = builder.buildNonTerminal(SyntaxNodeKind.Modifier, [builder.buildBasicTerminal(SyntaxNodeKind.PublicToken)])
        let modList = builder.buildNonTerminal(
            SyntaxNodeKind.ModifierList,
            [foreignMod, builder.buildSpace(1), publicMod]
        )
        let start = CodePosition(1, 1, FileInfos("", ""))
        let mods = SyntaxNodeImplTranslator.translateList<Modifier>(modList, start, None)
        @Expect(mods.size, 1)
        // "foreign " occupies columns 1..8, so "public" starts at column 9.
        @Expect(mods[0].nodePos.beginColumn, 9)
        @Expect(mods[0].nodePos.endColumn, 15)
    }

    @TestCase
    func parseTokensAllNlRefreshFalseReturnsNoneWithoutOob(): Unit {
        let allNl = Tokens([Token(TokenKind.NL), Token(TokenKind.NL)])
        let (node, _) = Parser.parseTokens(allNl, false)
        @Expect(node.isNone(), true)
    }
}
