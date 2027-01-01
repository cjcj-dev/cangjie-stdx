// Copyright (c) Huawei Technologies Co., Ltd. 2027. All rights reserved.
// Licensed under Apache-2.0 with Runtime Library Exception.

package stdx.contract.macros.tokens

import std.ast.{Token, Tokens}
import std.unittest.*
import std.unittest.testmacro.*

@Test
func namedArgumentSkipsSeparators() {
    let tokens = Tokens([Token(LPAREN), Token(NL), Token(IDENTIFIER, "label"), Token(SEMI),
        Token(COLON), Token(NL), Token(IDENTIFIER, "value")])
    @Expect(isNamedArgumentLabel(tokens, 2))
    @Expect(precededByColon(tokens, 6))
    @Expect(followsNamedArgumentLabel(tokens, 6))
    @Expect(!followsNamedArgumentLabel(tokens[2..], 4))
}

@Test
func bindingsRespectTokenRange() {
    let bindings = quote({ a: Int64 => a } case Some(b) => b catch (c: Exception) { throw c })
    let names = lambdaAndCaseBindingSpans(bindings, 0, bindings.size)
    @Assert(names.size, 3)
    @Expect(names[0][1].value, "a")
    @Expect(names[1][1].value, "b")
    @Expect(names[2][1].value, "c")
    @Expect(lambdaAndCaseBindingSpans(bindings, names[2][0] - 2, names[2][0] + 1).isEmpty())
}
