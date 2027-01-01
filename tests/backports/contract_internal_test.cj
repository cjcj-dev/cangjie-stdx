// Copyright (c) Huawei Technologies Co., Ltd. 2027. All rights reserved.
// Licensed under Apache-2.0 with Runtime Library Exception.

package stdx.contract.macros.generate

import std.ast.{Token, Tokens, TryExpr, parseExpr}
import std.unittest.*
import std.unittest.testmacro.*
import stdx.contract.macros.syntax.FunctionContract
import stdx.contract.macros.tokens.{followsNamedArgumentLabel, isNamedArgumentLabel, lambdaAndCaseBindingSpans, precededByColon}
import stdx.contract.macros.validation.{declaredLocalNameSpans, isShadowedAt}

@Test
class ContractTraversalTest {
    @TestCase
    func namedArgumentSkipsSeparators(): Unit {
        let tokens = Tokens([Token(LPAREN), Token(NL), Token(IDENTIFIER, "label"), Token(SEMI),
            Token(COLON), Token(NL), Token(IDENTIFIER, "value")])
        @Expect(isNamedArgumentLabel(tokens, 2))
        @Expect(precededByColon(tokens, 6))
        @Expect(followsNamedArgumentLabel(tokens, 6))
        @Expect(!followsNamedArgumentLabel(tokens[2..], 4))
    }

    @TestCase
    func bindingScopesEndAtTheEnclosingBrace(): Unit {
        let tokens = quote({ let (x, y) = pair; x } x)
        let spans = declaredLocalNameSpans(tokens, 0, tokens.size)
        @Expect(isShadowedAt(spans, tokens.size - 3, "x"))
        @Expect(!isShadowedAt(spans, tokens.size - 1, "x"))
        let bindings = quote({ a: Int64 => a } case Some(b) => b catch (c: Exception) {})
        let names = lambdaAndCaseBindingSpans(bindings, 0, bindings.size)
        @Expect(names.size, 3)
        @Expect(names[0][1].value, "a")
        @Expect(names[1][1].value, "b")
        @Expect(names[2][1].value, "c")
        @Expect(lambdaAndCaseBindingSpans(bindings, names[2][0] - 2, names[2][0] + 1).isEmpty())
    }

    @TestCase
    func nestedReturnsRunChecksAfterFinally(): Unit {
        let expr = parseExpr(quote(try { if (ready) { return } } finally { finish() }))
        let deferred = [false]
        insertExitCheckInChildren(expr, quote(checkExit()), usedDeferFlag: Some(deferred))
        @Expect(deferred[0])
        let body = (expr as TryExpr).getOrThrow().finallyBlock
        @Expect(body.nodes.size, 2)
        @Expect(body.nodes[1].toTokens().toString().contains("checkExit"))
        @Expect(isCtorExitCheck(parseExpr(quote(if (_contract_ctor_enabled) { checkExit() }))))
        @Expect(!isCtorExitCheck(parseExpr(quote(if (_contract_ctor_type_enabled) { checkExit() }))))
    }

    @TestCase
    func catchChecksPreserveTheExceptionIdentityGuard(): Unit {
        let body = genConstructorCatch(FunctionContract(Tokens()), Token(IDENTIFIER, "enabled"), ConstructorExpansion())
        let wrapper = (parseExpr(quote(try { work() } catch (_contract_exception: Exception) { $(body) })) as TryExpr)
            .getOrThrow()
        injectCatchInvariants(wrapper, quote(if (enabled) { checkInvariant() }))
        let nodes = wrapper.catchBlocks[0].nodes
        @Expect(nodes.size, 3)
        @Expect(nodes[0].toTokens().toString().contains("checkInvariant"))
        @Expect(nodes[0].toTokens().toString().contains("refEq"))
        @Expect(nodes[1].toTokens().toString().contains("refEq"))
    }
}
