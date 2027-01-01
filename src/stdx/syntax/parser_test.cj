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

private class RenameMacro <: ASTRewriter {
    public override func rewrite(node: SyntaxTreeNode): SyntaxTreeNode {
        if (let Some(ref) <- (node as SymbolRef)) {
            if (ref.name == "M") {
                return SymbolRef("N", [])
            }
        }
        return node
    }
}

@Test
func testMacroRewritePreservesTokenLists() {
    let input = Tokens([Token(TokenKind.IDENTIFIER, "x")])
    let attrs = Tokens([Token(TokenKind.IDENTIFIER, "a")])
    for (tokens in [Tokens(), attrs]) {
        let created = MacroExpandExpr(SymbolRef("M", []), tokens, MacroExpandInput.WithParens(input))
        let expr = SyntaxNodeImplTranslator.translate((created.nodeImpl as NonTerminal).getOrThrow(),
            DEFAULT_START_POS, None).getOrThrow()
        let suffix = if (tokens.size == 0) { "(x)" } else { "[a](x)" }
        let result = RenameMacro().walk(expr)
        @Expect(result.toString(), "@N" + suffix)
        @Expect(expr.toString(), "@M" + suffix)
    }
}

@Test
func testShortNativeParseBuffer() {
    for (size in 0u8..4u8) {
        let node = unsafePointerCastFromUint8Array([size, 0, 0, 0])
        let tokens = unsafePointerCastFromUint8Array([0])
        try {
            genSyntaxFormatNode(node, tokens)
            @Fail("Accepted a parse buffer shorter than its size header")
        } catch (e: IllegalMemoryException) {
            @Expect(e.message.contains("Invalid buffer size"))
        }
    }
}

@Test
class NewlineAndUnsupportedNodesTest {
    @TestCase
    func newlineOnlyTokensHaveNoNode(): Unit {
        for (count in 1..4) {
            let tokens = Tokens(Array<Token>(count, {_ => Token(TokenKind.NL)}))
            for (refreshPos in [true, false]) {
                let (node, diags) = Parser.parseTokens(tokens, refreshPos)
                @Expect(node.isNone())
                @Expect(diags.size, 0)
            }
        }
    }

    @TestCase
    func unsupportedNodeStillThrows(): Unit {
        let tokens = Tokens([
            Token(TokenKind.NL),
            Token(TokenKind.AT),
            Token(TokenKind.IDENTIFIER, "Foo"),
            Token(TokenKind.LPAREN),
            Token(TokenKind.IDENTIFIER, "x"),
            Token(TokenKind.RPAREN)
        ])
        @ExpectThrows[UnsupportedException](Parser.parseTokens(tokens, true))
    }
}
