/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.syntax

import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*

@Test
func translatedChildrenKeepParentAndOffset() {
    let expr = BinaryExpr(SymbolRef("left", []), BinaryOpKind.Add, SymbolRef("right", []))
    @Expect(expr.lhs.nodePos.beginColumn, 1)
    @Expect(expr.rhs.nodePos.beginColumn, 8)
    @Expect(expr.rhs.parentNode == Some<SyntaxTreeNode>(expr))
}

@Test
func requiredChildRejectsTerminalParent() {
    let pos = DEFAULT_START_POS
    let expr = BinaryExpr(Terminal(SyntaxNodeKind.AddToken), pos, None, BinaryOpKind.Add,
        BinaryExprPosInfos(pos), BinaryExprPropInfos(PropInfo(), PropInfo()), [])
    try {
        let _ = expr.lhs
        @Fail("Expected a non-terminal parent")
    } catch (e: NoneValueException) {
        @Expect(e.message, NoneValueException().message)
    }
}

private class RecordingVisitor <: ASTVisitor {
    let visited = ArrayList<String>()

    public override func preAction(node: SyntaxTreeNode): PreActionMode {
        match (node) {
            case comment: Comment => visited.add(comment.content)
            case item: ImportSingle => visited.add(item.identifier)
            case item: ImportAlias => visited.add(item.identifier)
            case lit: LitConstStrExpr => visited.add(lit.rawValue)
            case _: StrInterpolationContent => visited.add("interpolation")
            case sym: SymbolRef => visited.add(sym.name)
            case _ => ()
        }
        return PreActionMode.Continue
    }
}

@Test
class ASTVisitorTest {
    @TestCase
    func visitsEveryGroupedImportInOrder(): Unit {
        let group = ImportMulti(["pkg"], [ImportSingle([], "First"), ImportAlias([], "Second", "Alias")],
            comments: [Comment("// imports")])
        let visitor = RecordingVisitor()
        visitor.walk(group)
        @Expect(visitor.visited.toArray(), ["// imports", "First", "Second"])
    }

    @TestCase
    func visitsStringPartsAndInterpolationExpressionInOrder(): Unit {
        let literal = (parseText(#""before${name}after""#).node.getOrThrow() as LitConstStrExpr).getOrThrow()
        let visitor = RecordingVisitor()
        visitor.walk(literal)
        @Expect(visitor.visited.toArray(), [literal.rawValue, "before", "interpolation", "name", "after"])
    }

    @TestCase
    func visitsConstructedNodesWithoutLeadingComments(): Unit {
        let group = ImportMulti(["pkg"], [ImportSingle([], "First")])
        let part = LitConstStrExpr(LitConstKind.StringLiteral, "text", 0, false, LitConstStrKind.StringLiteral, [])
        let literal = LitConstStrExpr(LitConstKind.StringLiteral, "text", 0, false, LitConstStrKind.StringLiteral,
            [StrLiteralPart.LitConstPart(part)])
        let visitor = RecordingVisitor()
        visitor.walk(group)
        visitor.walk(literal)
        @Expect(visitor.visited.toArray(), ["First", "text", "text"])
    }
}
