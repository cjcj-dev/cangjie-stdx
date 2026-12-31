/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.aspect_cj.plugins.collect_aspects

import std.unittest.*
import std.unittest.testmacro.*

@Test
class Wave18AspectCollectInternalTest {
    @TestCase
    func extractTopLevelParamListHandlesFunctionReturningSignatures(): Unit {
        @Expect(extractTopLevelParamList("(Int64)->(Bool)->Unit"), Some("(Int64)"))
        @Expect(extractTopLevelParamList("((Int64)->Bool)->(String)->Unit"), Some("((Int64)->Bool)"))
        @Expect(extractTopLevelParamList("()->Unit"), Some("()"))
        @Expect(extractTopLevelParamList("(Int64, (Bool)->Int64) -> (Unit)->Unit"), Some("(Int64, (Bool)->Int64)"))
        @Expect(extractTopLevelParamList("(Int64)"), None)
        @Expect(extractTopLevelParamList("((Int64)->Unit"), None)
        @Expect(extractTopLevelParamList("Int64->Unit"), None)
    }
}
