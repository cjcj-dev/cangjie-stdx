/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.contract.macros.generate

import stdx.contract.macros.syntax.{FunctionContract}
import std.ast.{ASTException, AssignExpr, Block, CallExpr, DoWhileExpr, Expr, ForInExpr, FuncDecl, IfExpr, MatchExpr, Node, PrimaryCtorDecl, RefExpr, ReturnExpr, SynchronizedExpr, ToTokens, Token, Tokens, TryExpr, VarDecl, WhileExpr, parseDecl, parseExpr}
import std.collection.{ArrayList, HashSet, contains, isEmpty}

/**
 * @brief Injects constructor contract checks directly into the primary constructor body.
 *
 * Field initialization cannot be moved into a helper function, so the checks are
 * inlined: `$pre` arguments are snapshotted into plain `let` bindings at entry, and
 * every exit — bare `return` and exceptional exits included — runs the exit checks
 * inside a generated wrapper.
 *
 * @param contract The parsed constructor contract clauses.
 * @param owner The primary constructor declaration the contract was attached to.
 * @return The rewritten constructor tokens.
 */
public func genConstructorContract(contract: FunctionContract, owner: PrimaryCtorDecl): Tokens {
    genConstructorBody(contract, owner.block)
    owner.toTokens()
}

/**
 * @brief Injects constructor contract checks into a constructor surfaced as an ordinary
 * `FuncDecl` named `init`.
 *
 * Some toolchains surface a primary constructor as an ordinary `FuncDecl` named
 * `init`; this entry point applies the same inlining as `genConstructorContract`
 * to that shape.
 *
 * @param contract The parsed constructor contract clauses.
 * @param owner The `init` function declaration the contract was attached to.
 * @return The rewritten constructor tokens.
 */
public func genConstructorFuncContract(contract: FunctionContract, owner: FuncDecl): Tokens {
    genConstructorBody(contract, owner.block)
    owner.toTokens()
}

/// Pieces generated once per constructor expansion and shared by the entry and catch emitters.
class ConstructorExpansion {
    /// Auxiliary-variable holders; declared in both check modes.
    let holderNodes = ArrayList<Node>()
    /// Entry checks (`requires`, `throws` declarations, `$pre` bindings). When `$pre`
    /// snapshots are present these are emitted inside the checked branch so the snapshots
    /// are not evaluated with checks disabled.
    let checkNodes = ArrayList<Node>()
    var throwsDeclared = false
    var throwsActive = Tokens()
    var throwsViolations = Tokens()
    var exitCheckTokens: ?Tokens = None
    var hasPreSnapshots = false
}

func genConstructorBody(contract: FunctionContract, block: Block): Unit {
    if (contract.clauses.isEmpty()) {
        return
    }

    let names = auxiliaryNames(contract)
    block.nodes = rewriteAuxiliaryMacros(block, names).nodes
    // Render the unchecked body now: `insertExitCheck` rewrites nested blocks in place, so
    // rendering afterwards would leak the generated exit checks (which read the `$pre`
    // snapshot bindings) into the check-disabled branch where those bindings do not exist.
    let plainTokens = constructorPlainBodyTokens(ArrayList<Node>(block.nodes))

    let enabled = Token(IDENTIFIER, "_contract_ctor_enabled")
    let expansion = buildConstructorExpansion(contract, names, enabled)
    let usedDeferredFinally = [false]
    let bodyNodes = insertExitCheck(ArrayList<Node>(block.nodes), expansion.exitCheckTokens,
        usedDeferFlag: Some(usedDeferredFinally))
    let (prefix, rest) = splitConstructorSuperCall(bodyNodes)

    // The body always runs inside a wrapper so the type-level invariant injection can
    // also guard the exceptional exit; exits include exceptional ones.
    let catchNodes = genConstructorCatch(contract, enabled, expansion)
    block.nodes = prefix
    block.nodes.add(parseDecl(quote(let $(enabled) = _contract_gateEnabled())))
    // Records an exception escaping this constructor's own exit checks (`ensures`/`throws`).
    // A failure there is a contract violation, not an exceptional exit (spec §3.3.2), so the
    // wrapper catch must not run the type invariants or the `throws` dispatch for it. The
    // wrapper catch compares the propagating exception against this record by reference:
    // a user `catch` may swallow the violation and let the body throw something else, which
    // must still take the exceptional-exit path.
    block.nodes.add(parseDecl(quote(var _contract_ctor_exit_failure: ?Exception = None)))
    // Set only while this constructor's own exit checks run; reset in `finally` so no
    // exception path can leave it set.
    if (expansion.exitCheckTokens.isSome()) {
        block.nodes.add(parseDecl(quote(var _contract_ctor_in_exit_check = false)))
    }
    if (usedDeferredFinally[0]) {
        block.nodes.add(parseDecl(quote(var _contract_ctor_try_ret = false)))
    }
    block.nodes.add(all: expansion.holderNodes)
    if (expansion.hasPreSnapshots) {
        // `$pre` arguments must not run while checks are disabled, but a constructor
        // cannot early-return before field initialization. Bind the snapshots inside the
        // checked branch together with the exit checks that read them, and let the
        // disabled branch run the untouched body.
        let checkedBody = Tokens()
        checkedBody.append(quote(try {
            $(rest)
        } catch (_contract_exception: Exception) {
            $(catchNodes)
        }))
        block.nodes.add(parseExpr(quote(
            if ($(enabled)) {
                $(expansion.checkNodes)
                $(checkedBody)
            } else {
                $(plainTokens)
            }
        )))
    } else {
        block.nodes.add(all: expansion.checkNodes)
        block.nodes.add(parseExpr(quote(try {
            $(rest)
        } catch (_contract_exception: Exception) {
            $(catchNodes)
        })))
    }
}

/// Build the entry declarations and the per-exit check tokens of the constructor contract.
func buildConstructorExpansion(contract: FunctionContract, names: HashSet<String>,
    enabled: Token): ConstructorExpansion {
    let expansion = ConstructorExpansion()
    expansion.holderNodes.add(all: genConstructorVariables(contract, names))

    let requiresChecks = genRequiresChecks(contract, "init", names)
    if (requiresChecks.size > 0) {
        expansion.checkNodes.add(parseExpr(quote(if ($(enabled)) { $(requiresChecks) })))
    }

    let (throwsDecls, throwsActive, throwsViolations) = genThrows(contract, names)
    expansion.checkNodes.add(all: throwsDecls)
    expansion.throwsDeclared = throwsDecls.size > 0
    expansion.throwsActive = throwsActive
    expansion.throwsViolations = throwsViolations

    let preBindings = ArrayList<Node>()
    let ensuresChecks = genEnsures(contract, preBindings, names)
    expansion.checkNodes.add(all: preBindings)
    expansion.hasPreSnapshots = preBindings.size > 0

    let exitTokens = Tokens()
    if (expansion.throwsDeclared) {
        exitTokens.append(constructorNormalThrows(enabled, throwsActive, contract))
    }
    exitTokens.append(ensuresChecks)
    // One guard per exit; nested bare `return` statements get their own copy so no
    // exit can skip the checks.
    expansion.exitCheckTokens = if (exitTokens.size == 0) {
        None
    } else {
        // Flag the exit-check region so an exception escaping it can be told apart from an
        // exceptional exit (spec §3.3.2). The flag is reset in `finally`, so a user `catch`
        // that swallows a violation cannot leave it set; the escaping exception is recorded
        // instead, and the wrapper catch identifies it by reference.
        let tokens = quote(
            if ($(enabled)) {
                _contract_ctor_in_exit_check = true
                try {
                    $(exitTokens)
                } catch (_contract_exit_exception: Exception) {
                    if (_contract_ctor_in_exit_check) {
                        _contract_ctor_exit_failure = _contract_exit_exception
                    }
                    throw _contract_exit_exception
                } finally {
                    _contract_ctor_in_exit_check = false
                }
            }
        )
        Some(tokens)
    }
    expansion
}

/// The normal-exit `throws` check of a constructor.
func constructorNormalThrows(enabled: Token, throwsActive: Tokens, contract: FunctionContract): Tokens {
    let normalThrows = Tokens()
    let message = throwsNormalMessage("init", throwsClauseText(contract))
    appendStatement(normalThrows,
        quote(
        if ($(enabled) && ($(throwsActive) false)) { throw ContractCheckThrowsException(message: $(message)) }
    ))
    normalThrows
}

/// Split a super call (which must stay first) from the remaining constructor nodes.
func splitConstructorSuperCall(bodyNodes: ArrayList<Node>): (ArrayList<Node>, ArrayList<Node>) {
    let hasSuper = bodyNodes.size > 0 && isSuperCall(bodyNodes[0])
    let prefix = ArrayList<Node>()
    if (hasSuper) {
        prefix.add(bodyNodes[0])
    }
    let rest = ArrayList<Node>()
    let start = if (hasSuper) { 1 } else { 0 }
    for (index in start..bodyNodes.size) {
        rest.add(bodyNodes[index])
    }
    (prefix, rest)
}

/// Render the constructor body without its leading super call, one statement per line.
/// Must run before `insertExitCheck`, which rewrites nested blocks in place and would
/// otherwise contaminate the rendered tokens with generated exit checks.
func constructorPlainBodyTokens(nodes: ArrayList<Node>): Tokens {
    let (_, plainRest) = splitConstructorSuperCall(nodes)
    let tokens = Tokens()
    for (node in plainRest) {
        // A statement's tokens carry no trailing separator; without an explicit NL the
        // concatenated statements re-parse as one malformed expression.
        tokens.append(node.toTokens()).append(Token(NL))
    }
    tokens
}

/// The catch body of the constructor wrapper: contract exceptions pass through, other
/// exceptions first run the contract-exception dispatch and the `throws` violation check.
func genConstructorCatch(contract: FunctionContract, enabled: Token,
    expansion: ConstructorExpansion): Tokens {
    let catchNodes = Tokens()
    // An exception escaping this constructor's own exit checks (`ensures`/`throws`) is a
    // contract violation, not an exceptional exit (spec §3.3.2): rethrow it before the
    // exceptional-exit invariants and `throws` handling. The record is compared by
    // reference, so an exception the user threw after swallowing the violation is still
    // treated as an exceptional exit.
    appendStatement(catchNodes,
        quote(
        if (_contract_ctor_exit_failure.isSome() &&
            refEq(_contract_ctor_exit_failure.getOrThrow(), _contract_exception)) {
            throw _contract_exception
        }
    ))
    if (expansion.throwsDeclared) {
        catchNodes.append(
            quote(
            if (isContractException(_contract_exception)) { throw _contract_exception }
        ))
        let message = throwsExceptionalMessage("init", throwsClauseText(contract))
        appendStatement(catchNodes,
            quote(
            if ($(enabled) && ($(expansion.throwsViolations) false)) {
                throw ContractCheckThrowsException(
                    message: $(message) + _contract_exception.message,
                    cause: Some(_contract_exception))
            }
        ))
    }
    catchNodes.append(quote(throw _contract_exception))
    catchNodes
}

/// Declare one holder per function-level `variable` clause.
func genConstructorVariables(contract: FunctionContract, names: HashSet<String>): ArrayList<Node> {
    let declarations = ArrayList<Node>()
    for (clause in contract.clauses) {
        if (let Variable(variable) <- clause) {
            declarations.add(parseDecl(auxiliaryHolderDecl(variable, names)))
        }
    }
    declarations
}

func isSuperCall(node: Node): Bool {
    if (node is Expr) {
        let expression = (node as Expr).getOrThrow()
        if (expression is CallExpr) {
            let call = (expression as CallExpr).getOrThrow()
            if (call.callFunc is RefExpr) {
                return (call.callFunc as RefExpr).getOrThrow().identifier.value == "super"
            }
        }
    }
    false
}

func genThrows(contract: FunctionContract, names: HashSet<String>): (ArrayList<Node>, Tokens, Tokens) {
    let (statements, active, violations, _, _) =
        throwsClauseTable(contract, Some(Token(IDENTIFIER, "_contract_ctor_enabled")), names)
    let declarations = ArrayList<Node>()
    for (statement in statements) {
        declarations.add(parseDecl(statement))
    }
    (declarations, active, violations)
}

func genEnsures(contract: FunctionContract, preBindings: ArrayList<Node>,
    names: HashSet<String>): Tokens {
    let checks = Tokens()
    var snapshotId: Int64 = 0
    for (clause in contract.clauses) {
        if (let Ensures(c) <- clause) {
            let (expression, nextSnapshotId) = splicePreSnapshots(c.condition, names, snapshotId,
                {value: Tokens, id: Int64 =>
                    let name = Token(IDENTIFIER, "_contract_pre_" + (id + 1).toString())
                    // The binding itself is emitted inside the checked branch (see
                    // `genConstructorBody`), so with checks disabled `$pre` never runs.
                    // A plain `let` also allows `$pre` arguments to read mutable locals,
                    // which a capturing lambda could not.
                    preBindings.add(parseDecl(quote(let $(name) = $(value))))
                    (quote($(name)), id + 1)
                })
            snapshotId = nextSnapshotId
            appendEnsuresCheck(checks, expression, EnsuresTarget(c.ret, quote(()), "init", c.tokens))
        }
    }
    checks
}

func throwsClauseText(contract: FunctionContract): String {
    var text = ""
    for (clause in contract.clauses) {
        if (let Throws(c) <- clause) {
            text += escapeInterpolationText(c.tokens.toString()) + "\n"
        }
    }
    text
}

/// Insert the exit check before every bare `return` in the statement list (including
/// returns nested in `if`/loops/`try`/`match` blocks) and at the end of the list when
/// it has no top-level return. Lambda and local-function bodies are left alone.
func insertExitCheck(nodes: ArrayList<Node>, exitCheckTokens: ?Tokens, appendAtEnd!: Bool = true,
    deferReturnFlag!: ?Token = None, usedDeferFlag!: ?Array<Bool> = None): ArrayList<Node> {
    let check = match (exitCheckTokens) {
        case Some(value) => value
        case None => return nodes
    }
    let output = ArrayList<Node>()
    var sawReturn = false
    for (node in nodes) {
        if (isReturnNode(node)) {
            if (let Some(flag) <- deferReturnFlag) {
                output.add(parseExpr(quote($(flag) = true)))
                if (let Some(used) <- usedDeferFlag) {
                    used[0] = true
                }
            } else {
                output.add(parseExpr(check))
            }
            output.add(node)
            sawReturn = true
            continue
        }
        insertExitCheckInChildren(node, check, deferReturnFlag: deferReturnFlag, usedDeferFlag: usedDeferFlag)
        output.add(node)
    }
    if (!sawReturn && appendAtEnd) {
        output.add(parseExpr(check))
    }
    output
}

/// The else branch accessor throws when absent; surface it as an option instead.
func ctorElseBranch(ifExpr: IfExpr): ?Expr {
    try {
        Some(ifExpr.elseExpr)
    } catch (e: ASTException) {
        None
    }
}

/// Rewrite the nested blocks of one statement so that `return` inside them still runs the
/// exit check. Nested blocks never get a check appended at the end: falling out of an
/// `if`/loop/`try`/`match` body flows back into an enclosing scope that already checks.
func insertExitCheckInChildren(node: Node, check: Tokens, deferReturnFlag!: ?Token = None,
    usedDeferFlag!: ?Array<Bool> = None): Unit {
    if (let variable: VarDecl <- node) {
        // A `let`/`var` initializer is an ordinary expression, so a `return` nested in it
        // (for example an `if` that supplies the declared type) is a constructor exit and
        // must run the checks like any other.
        if (let Some(initializer) <- varDeclInitializer(variable)) {
            insertExitCheckInChildren(initializer, check, deferReturnFlag: deferReturnFlag,
                usedDeferFlag: usedDeferFlag)
        }
        return
    }
    if (!(node is Expr)) {
        return
    }
    let expression = (node as Expr).getOrThrow()
    if (expression is IfExpr) {
        insertExitCheckInIf((expression as IfExpr).getOrThrow(), check, deferReturnFlag: deferReturnFlag,
            usedDeferFlag: usedDeferFlag)
    } else if (expression is WhileExpr) {
        insertExitCheckInBlock((expression as WhileExpr).getOrThrow().block, check,
            deferReturnFlag: deferReturnFlag, usedDeferFlag: usedDeferFlag)
    } else if (expression is DoWhileExpr) {
        insertExitCheckInBlock((expression as DoWhileExpr).getOrThrow().block, check,
            deferReturnFlag: deferReturnFlag, usedDeferFlag: usedDeferFlag)
    } else if (expression is ForInExpr) {
        insertExitCheckInBlock((expression as ForInExpr).getOrThrow().block, check,
            deferReturnFlag: deferReturnFlag, usedDeferFlag: usedDeferFlag)
    } else if (expression is MatchExpr) {
        insertExitCheckInMatch((expression as MatchExpr).getOrThrow(), check,
            deferReturnFlag: deferReturnFlag, usedDeferFlag: usedDeferFlag)
    } else if (expression is TryExpr) {
        insertExitCheckInTry((expression as TryExpr).getOrThrow(), check,
            deferReturnFlag: deferReturnFlag, usedDeferFlag: usedDeferFlag)
    } else if (let assignExpr: AssignExpr <- expression) {
        // An assignment LHS/RHS can contain a nested `if`/`match`/`try` that returns early.
        insertExitCheckInChildren(assignExpr.leftExpr, check, deferReturnFlag: deferReturnFlag,
            usedDeferFlag: usedDeferFlag)
        insertExitCheckInChildren(assignExpr.rightExpr, check, deferReturnFlag: deferReturnFlag,
            usedDeferFlag: usedDeferFlag)
    } else if (let syncExpr: SynchronizedExpr <- expression) {
        // A `return` inside `synchronized (m) { ... }` leaves the constructor through the
        // lock release, which is still a normal exit and must run the checks.
        insertExitCheckInBlock(syncExpr.block, check, deferReturnFlag: deferReturnFlag,
            usedDeferFlag: usedDeferFlag)
    } else if (expression is Block) {
        // `unsafe { ... }` surfaces as a Block expression; a `return` inside it is a normal
        // constructor exit and must run the checks.
        insertExitCheckInBlock((expression as Block).getOrThrow(), check,
            deferReturnFlag: deferReturnFlag, usedDeferFlag: usedDeferFlag)
    }
    // Lambdas and local functions keep their own `return` semantics; skip them.
}

/// The initializer of a `let`/`var` declaration, or `None` when it has none.
/// `VarDecl.expr` throws on a declaration without an initializer.
func varDeclInitializer(variable: VarDecl): ?Expr {
    try {
        Some(variable.expr)
    } catch (_: ASTException) {
        None
    }
}

/// Rewrite the nodes of one nested block so a `return` inside it runs the exit check.
func insertExitCheckInBlock(block: Block, check: Tokens, deferReturnFlag!: ?Token = None,
    usedDeferFlag!: ?Array<Bool> = None): Unit {
    block.nodes = insertExitCheck(ArrayList<Node>(block.nodes), Some(check), appendAtEnd: false,
        deferReturnFlag: deferReturnFlag, usedDeferFlag: usedDeferFlag)
}

func insertExitCheckInIf(ifExpr: IfExpr, check: Tokens, deferReturnFlag!: ?Token = None,
    usedDeferFlag!: ?Array<Bool> = None): Unit {
    insertExitCheckInBlock(ifExpr.ifBlock, check, deferReturnFlag: deferReturnFlag,
        usedDeferFlag: usedDeferFlag)
    // `else` surfaces as a block; `else if` surfaces as a nested IfExpr. Both are
    // covered: the block is rewritten here, the nested if by the recursive walk.
    match (ctorElseBranch(ifExpr)) {
        case Some(elseBranch) =>
            if (elseBranch is Block) {
                insertExitCheckInBlock((elseBranch as Block).getOrThrow(), check,
                    deferReturnFlag: deferReturnFlag, usedDeferFlag: usedDeferFlag)
            } else {
                insertExitCheckInChildren(elseBranch, check, deferReturnFlag: deferReturnFlag,
                    usedDeferFlag: usedDeferFlag)
            }
        case None => ()
    }
}

func insertExitCheckInMatch(matchExpr: MatchExpr, check: Tokens, deferReturnFlag!: ?Token = None,
    usedDeferFlag!: ?Array<Bool> = None): Unit {
    // A `return` inside a match case is a normal exit and must run the checks too.
    // Every case body is exposed as a block, even the brace-less form.
    for (matchCase in matchExpr.matchCases) {
        let caseBlock: ?Block = try {
            Some(matchCase.block)
        } catch (_: ASTException) {
            None
        }
        if (let Some(block) <- caseBlock) {
            insertExitCheckInBlock(block, check, deferReturnFlag: deferReturnFlag,
                usedDeferFlag: usedDeferFlag)
        }
    }
}

func prependFlagReset(block: Block, flag: Token): Unit {
    let updated = ArrayList<Node>()
    updated.add(parseExpr(quote($(flag) = false)))
    for (existing in block.nodes) {
        updated.add(existing)
    }
    block.nodes = updated
}

func insertExitCheckInTry(tryExpr: TryExpr, check: Tokens, deferReturnFlag!: ?Token = None,
    usedDeferFlag!: ?Array<Bool> = None): Unit {
    let finallyBlock: ?Block = try {
        Some(tryExpr.finallyBlock)
    } catch (_: ASTException) {
        None
    }
    let hasFinally = match (finallyBlock) {
        case Some(block) => !block.nodes.isEmpty()
        case None => false
    }
    if (!hasFinally) {
        insertExitCheckInBlock(tryExpr.tryBlock, check, deferReturnFlag: deferReturnFlag,
            usedDeferFlag: usedDeferFlag)
        for (catchBlock in tryExpr.catchBlocks) {
            insertExitCheckInBlock(catchBlock, check, deferReturnFlag: deferReturnFlag,
                usedDeferFlag: usedDeferFlag)
            if (let Some(flag) <- deferReturnFlag) {
                prependFlagReset(catchBlock, flag)
            }
        }
        return
    }
    let fBlock = finallyBlock.getOrThrow()
    if (let Some(outerFlag) <- deferReturnFlag) {
        // Inside an enclosing `try ... finally`: keep deferring until the outermost `finally` finishes.
        insertExitCheckInBlock(tryExpr.tryBlock, check, deferReturnFlag: Some(outerFlag),
            usedDeferFlag: usedDeferFlag)
        for (catchBlock in tryExpr.catchBlocks) {
            insertExitCheckInBlock(catchBlock, check, deferReturnFlag: Some(outerFlag),
                usedDeferFlag: usedDeferFlag)
            prependFlagReset(catchBlock, outerFlag)
        }
        insertExitCheckInBlock(fBlock, check, deferReturnFlag: Some(outerFlag),
            usedDeferFlag: usedDeferFlag)
        return
    }
    // Outermost `try ... finally`: defer exit checks for bare `return`s inside `try`/`catch`
    // until after `finally` runs, so `finally` mutations are observed by `ensures`/invariants.
    let flag = Token(IDENTIFIER, "_contract_ctor_try_ret")
    let tryUsed = [false]
    insertExitCheckInBlock(tryExpr.tryBlock, check, deferReturnFlag: Some(flag),
        usedDeferFlag: Some(tryUsed))
    let hadTryReturn = tryUsed[0]
    for (catchBlock in tryExpr.catchBlocks) {
        insertExitCheckInBlock(catchBlock, check, deferReturnFlag: Some(flag),
            usedDeferFlag: Some(tryUsed))
        if (hadTryReturn) {
            prependFlagReset(catchBlock, flag)
        }
    }
    // A `return` directly inside the outermost `finally` exits immediately.
    insertExitCheckInBlock(fBlock, check)
    if (tryUsed[0]) {
        if (let Some(outerUsed) <- usedDeferFlag) {
            outerUsed[0] = true
        }
        fBlock.nodes.add(parseExpr(quote(
            if ($(flag)) {
                $(flag) = false
                $(check)
            }
        )))
    }
}

func isReturnNode(node: Node): Bool {
    if (node is Expr) {
        (node as Expr).getOrThrow() is ReturnExpr
    } else {
        false
    }
}

/// Add the enclosing type's invariant checks to a primary constructor exit.
internal func injectConstructorInvariants(owner: PrimaryCtorDecl, checks: Tokens): Unit {
    injectConstructorBlockInvariants(owner.block, checks)
}

internal func injectConstructorFuncInvariants(owner: FuncDecl, checks: Tokens): Unit {
    injectConstructorBlockInvariants(owner.block, checks)
}

func injectConstructorBlockInvariants(block: Block, checks: Tokens): Unit {
    if (checks.size == 0) {
        return
    }
    let gate = Token(IDENTIFIER, "_contract_ctor_type_enabled")
    let entry = parseDecl(quote(let $(gate) = _contract_gateEnabled()))
    let invariantTokens = quote(if ($(gate)) { $(checks) })
    let original = ArrayList<Node>(block.nodes)
    let hasSuper = original.size > 0 && isSuperCall(original[0])
    let output = ArrayList<Node>()
    if (hasSuper) {
        output.add(original[0])
    }
    output.add(entry)
    let body = ArrayList<Node>()
    let start = if (hasSuper) { 1 } else { 0 }
    for (index in start..original.size) {
        body.add(original[index])
    }
    let wrapper = lastTryExpr(body)
    match (wrapper) {
        case Some(tryExpr) =>
            // Declaration-level contract present: the generated wrapper is the trailing
            // try expression. Invariants go before every exit check inside the try and
            // first inside every catch, which also covers contract exceptions.
            let usedInvDeferred = [false]
            tryExpr.tryBlock.nodes = insertInvariantsWrapper(tryExpr.tryBlock, invariantTokens,
                usedDeferFlag: Some(usedInvDeferred))
            injectCatchInvariants(tryExpr, invariantTokens)
            if (usedInvDeferred[0]) {
                output.add(parseDecl(quote(var _contract_ctor_inv_try_ret = false)))
            }
            for (node in body) {
                output.add(node)
            }
        case None =>
            // No declaration-level contract: wrap the body so invariants also guard the
            // exceptional exit. The normal-exit check stays outside the wrapper so a
            // failing invariant runs exactly once per exit; bare `return`s get their own copy.
            let usedDeferredFinally = [false]
            let guarded = insertExitCheck(body, Some(invariantTokens), appendAtEnd: false,
                usedDeferFlag: Some(usedDeferredFinally))
            if (usedDeferredFinally[0]) {
                output.add(parseDecl(quote(var _contract_ctor_try_ret = false)))
            }
            output.add(parseExpr(quote(try {
                $(guarded)
            } catch (_contract_exception: Exception) {
                $(parseExpr(invariantTokens))
                throw _contract_exception
            })))
            output.add(parseExpr(invariantTokens))
    }
    block.nodes = output
}

/// The declaration-level wrapper is the trailing try of the constructor body. A
/// user-written `try` must not be mistaken for it: the generated wrapper
/// has exactly one catch, whose block ends by rethrowing `_contract_exception`.
func lastTryExpr(nodes: ArrayList<Node>): ?TryExpr {
    var found: ?TryExpr = None
    for (node in nodes) {
        if (let Some(tryExpr) <- asGeneratedCtorWrapper(node)) {
            found = Some(tryExpr)
        }
    }
    found
}

/// The generated constructor wrapper in `node`, if `node` is one.
func asGeneratedCtorWrapper(node: Node): ?TryExpr {
    if (let expression: Expr <- node) {
        if (let tryExpr: TryExpr <- expression) {
            if (isGeneratedCtorWrapper(tryExpr)) {
                return Some(tryExpr)
            }
        }
    }
    None
}

/// Shape test for the try expression generated by `genConstructorBody`: a single
/// `catch (_contract_exception: Exception)` whose block rethrows. A user-written `try`
/// only collides when it binds the same reserved name.
func isGeneratedCtorWrapper(tryExpr: TryExpr): Bool {
    if (tryExpr.catchBlocks.size != 1) {
        return false
    }
    let catchBlock = tryExpr.catchBlocks[0]
    if (catchBlock.nodes.isEmpty()) {
        return false
    }
    let last = catchBlock.nodes[catchBlock.nodes.size - 1]
    if (!(last is Expr)) {
        return false
    }
    // Contains-based like `isCtorExitCheck`: token rendering inserts separators.
    let text = (last as Expr).getOrThrow().toTokens().toString()
    text.contains("throw") && text.contains("_contract_exception")
}

/// Main try block of the constructor: invariants before every exit check, or at the
/// block tail (itself an exit) when no exit check exists.
func insertInvariantsWrapper(block: Block, invariantTokens: Tokens,
    usedDeferFlag!: ?Array<Bool> = None): ArrayList<Node> {
    let _ = injectCtorExitIfBlock(block, invariantTokens, appendWhenMissing: true,
        usedDeferFlag: usedDeferFlag)
    block.nodes
}

func isDeferredCtorReturnFlag(node: Node): Bool {
    if (let expression: Expr <- node) {
        if (let assignExpr: AssignExpr <- expression) {
            return isSingleIdentifier(assignExpr.leftExpr.toTokens(), "_contract_ctor_try_ret") &&
                assignExpr.rightExpr.toTokens().toString().trimAscii() == "true"
        }
    }
    false
}

/// Place the invariant check before each constructor exit check (`if (_contract_ctor_enabled)`)
/// emitted by the declaration-level expansion, including nested copies. `appendWhenMissing`
/// marks the constructor's main try block, whose tail is itself an exit.
func injectCtorExitIfBlock(block: Block, invariantTokens: Tokens, appendWhenMissing!: Bool = false,
    deferReturnFlag!: ?Token = None, usedDeferFlag!: ?Array<Bool> = None): Bool {
    let output = ArrayList<Node>()
    var inserted = false
    var previousWasCheck = false
    for (node in ArrayList<Node>(block.nodes)) {
        var emittedCheck = false
        if (isCtorExitCheck(node)) {
            output.add(parseExpr(invariantTokens))
            inserted = true
            emittedCheck = true
        } else if (isDeferredCtorReturnFlag(node)) {
            // Bare return already deferred to enclosing `finally`; invariant will be
            // injected before the deferred exit check inside `finally`.
            emittedCheck = true
        } else if (isReturnNode(node) && !previousWasCheck) {
            // A bare `return` is a normal exit even when the member contract declares no
            // ensures/throws exit check to attach the invariant to.
            if (let Some(flag) <- deferReturnFlag) {
                output.add(parseExpr(quote($(flag) = true)))
                if (let Some(used) <- usedDeferFlag) {
                    used[0] = true
                }
            } else {
                output.add(parseExpr(invariantTokens))
            }
            inserted = true
            emittedCheck = true
        }
        previousWasCheck = emittedCheck
        let childInserted = injectCtorInvariantsInChildren(node, invariantTokens,
            deferReturnFlag: deferReturnFlag, usedDeferFlag: usedDeferFlag)
        inserted = inserted || childInserted
        output.add(node)
    }
    // The block tail is itself an exit unless it is one of the exits already guarded above.
    let endsWithExit = endsWithCtorExit(output)
    if (appendWhenMissing && !endsWithExit) {
        output.add(parseExpr(invariantTokens))
        inserted = true
    }
    block.nodes = output
    inserted
}

func endsWithCtorExit(nodes: ArrayList<Node>): Bool {
    if (nodes.isEmpty()) {
        return false
    }
    let last = nodes[nodes.size - 1]
    isReturnNode(last) || isCtorExitCheck(last)
}

func injectCtorInvariantsInChildren(node: Node, invariantTokens: Tokens,
    deferReturnFlag!: ?Token = None, usedDeferFlag!: ?Array<Bool> = None): Bool {
    if (let variable: VarDecl <- node) {
        // The initializer can hold a `return`; inject there so the early exit never skips
        // the type invariant. A declaration has no fall-through exit of its own.
        if (let Some(initializer) <- varDeclInitializer(variable)) {
            return injectCtorInvariantsInChildren(initializer, invariantTokens,
                deferReturnFlag: deferReturnFlag, usedDeferFlag: usedDeferFlag)
        }
        return false
    }
    if (!(node is Expr)) {
        return false
    }
    let expression = (node as Expr).getOrThrow()
    if (expression is IfExpr) {
        return injectCtorInvariantsInIf((expression as IfExpr).getOrThrow(), invariantTokens,
            deferReturnFlag: deferReturnFlag, usedDeferFlag: usedDeferFlag)
    }
    if (expression is WhileExpr) {
        return injectCtorExitIfBlock((expression as WhileExpr).getOrThrow().block, invariantTokens,
            deferReturnFlag: deferReturnFlag, usedDeferFlag: usedDeferFlag)
    }
    if (expression is DoWhileExpr) {
        return injectCtorExitIfBlock((expression as DoWhileExpr).getOrThrow().block, invariantTokens,
            deferReturnFlag: deferReturnFlag, usedDeferFlag: usedDeferFlag)
    }
    if (expression is ForInExpr) {
        return injectCtorExitIfBlock((expression as ForInExpr).getOrThrow().block, invariantTokens,
            deferReturnFlag: deferReturnFlag, usedDeferFlag: usedDeferFlag)
    }
    if (expression is MatchExpr) {
        return injectCtorInvariantsInMatch((expression as MatchExpr).getOrThrow(), invariantTokens,
            deferReturnFlag: deferReturnFlag, usedDeferFlag: usedDeferFlag)
    }
    if (expression is TryExpr) {
        return injectCtorInvariantsInTry((expression as TryExpr).getOrThrow(), invariantTokens,
            deferReturnFlag: deferReturnFlag, usedDeferFlag: usedDeferFlag)
    }
    if (let assignExpr: AssignExpr <- expression) {
        let lhsInserted = injectCtorInvariantsInChildren(assignExpr.leftExpr, invariantTokens,
            deferReturnFlag: deferReturnFlag, usedDeferFlag: usedDeferFlag)
        let rhsInserted = injectCtorInvariantsInChildren(assignExpr.rightExpr, invariantTokens,
            deferReturnFlag: deferReturnFlag, usedDeferFlag: usedDeferFlag)
        return lhsInserted || rhsInserted
    }
    if (let syncExpr: SynchronizedExpr <- expression) {
        // A `return` inside `synchronized (m) { ... }` is a constructor exit reached
        // through the lock release; inject there as for any other nested block.
        return injectCtorExitIfBlock(syncExpr.block, invariantTokens,
            deferReturnFlag: deferReturnFlag, usedDeferFlag: usedDeferFlag)
    }
    if (expression is Block) {
        // `unsafe { ... }` surfaces as a Block expression, not a dedicated node; a `return`
        // inside it leaves the constructor and must run the checks like any other exit.
        return injectCtorExitIfBlock((expression as Block).getOrThrow(), invariantTokens,
            deferReturnFlag: deferReturnFlag, usedDeferFlag: usedDeferFlag)
    }
    false
}

func injectCtorInvariantsInIf(ifExpr: IfExpr, invariantTokens: Tokens,
    deferReturnFlag!: ?Token = None, usedDeferFlag!: ?Array<Bool> = None): Bool {
    var inserted = injectCtorExitIfBlock(ifExpr.ifBlock, invariantTokens,
        deferReturnFlag: deferReturnFlag, usedDeferFlag: usedDeferFlag)
    match (ctorElseBranch(ifExpr)) {
        case Some(elseBranch) =>
            if (elseBranch is Block) {
                let elseBlock = (elseBranch as Block).getOrThrow()
                let elseInserted = injectCtorExitIfBlock(elseBlock, invariantTokens,
                    deferReturnFlag: deferReturnFlag, usedDeferFlag: usedDeferFlag)
                inserted = inserted || elseInserted
            } else {
                let nested = injectCtorInvariantsInChildren(elseBranch, invariantTokens,
                    deferReturnFlag: deferReturnFlag, usedDeferFlag: usedDeferFlag)
                inserted = inserted || nested
            }
        case None => ()
    }
    inserted
}

func injectCtorInvariantsInMatch(matchExpr: MatchExpr, invariantTokens: Tokens,
    deferReturnFlag!: ?Token = None, usedDeferFlag!: ?Array<Bool> = None): Bool {
    // Match case bodies are exits too; keep the node set in sync with
    // `insertExitCheckInChildren`.
    var inserted = false
    for (matchCase in matchExpr.matchCases) {
        let caseBlock: ?Block = try {
            Some(matchCase.block)
        } catch (_: ASTException) {
            None
        }
        if (let Some(block) <- caseBlock) {
            let caseInserted = injectCtorExitIfBlock(block, invariantTokens,
                deferReturnFlag: deferReturnFlag, usedDeferFlag: usedDeferFlag)
            inserted = inserted || caseInserted
        }
    }
    inserted
}

func injectCtorInvariantsInTry(tryExpr: TryExpr, invariantTokens: Tokens,
    deferReturnFlag!: ?Token = None, usedDeferFlag!: ?Array<Bool> = None): Bool {
    // Nested user try: only exits reached from here matter; the constructor's own
    // wrapper is handled by the caller, and its catches by `injectCatchInvariants`.
    let finallyBlock: ?Block = try {
        Some(tryExpr.finallyBlock)
    } catch (_: ASTException) {
        None
    }
    let hasFinally = match (finallyBlock) {
        case Some(block) => !block.nodes.isEmpty()
        case None => false
    }
    if (!hasFinally) {
        var inserted = injectCtorExitIfBlock(tryExpr.tryBlock, invariantTokens,
            deferReturnFlag: deferReturnFlag, usedDeferFlag: usedDeferFlag)
        for (catchBlock in tryExpr.catchBlocks) {
            let catchInserted = injectCtorExitIfBlock(catchBlock, invariantTokens,
                deferReturnFlag: deferReturnFlag, usedDeferFlag: usedDeferFlag)
            if (let Some(flag) <- deferReturnFlag) {
                prependFlagReset(catchBlock, flag)
            }
            inserted = inserted || catchInserted
        }
        return inserted
    }
    let fBlock = finallyBlock.getOrThrow()
    if (let Some(outerFlag) <- deferReturnFlag) {
        var inserted = injectCtorExitIfBlock(tryExpr.tryBlock, invariantTokens,
            deferReturnFlag: Some(outerFlag), usedDeferFlag: usedDeferFlag)
        for (catchBlock in tryExpr.catchBlocks) {
            let catchInserted = injectCtorExitIfBlock(catchBlock, invariantTokens,
                deferReturnFlag: Some(outerFlag), usedDeferFlag: usedDeferFlag)
            prependFlagReset(catchBlock, outerFlag)
            inserted = inserted || catchInserted
        }
        let finallyInserted = injectCtorExitIfBlock(fBlock, invariantTokens,
            deferReturnFlag: Some(outerFlag), usedDeferFlag: usedDeferFlag)
        return inserted || finallyInserted
    }
    let flag = Token(IDENTIFIER, "_contract_ctor_inv_try_ret")
    let tryUsed = [false]
    var inserted = injectCtorExitIfBlock(tryExpr.tryBlock, invariantTokens,
        deferReturnFlag: Some(flag), usedDeferFlag: Some(tryUsed))
    let hadTryReturn = tryUsed[0]
    for (catchBlock in tryExpr.catchBlocks) {
        let catchInserted = injectCtorExitIfBlock(catchBlock, invariantTokens,
            deferReturnFlag: Some(flag), usedDeferFlag: Some(tryUsed))
        if (hadTryReturn) {
            prependFlagReset(catchBlock, flag)
        }
        inserted = inserted || catchInserted
    }
    let finallyInserted = injectCtorExitIfBlock(fBlock, invariantTokens)
    inserted = inserted || finallyInserted
    if (tryUsed[0]) {
        if (let Some(outerUsed) <- usedDeferFlag) {
            outerUsed[0] = true
        }
        fBlock.nodes.add(parseExpr(quote(
            if ($(flag)) {
                $(flag) = false
                $(invariantTokens)
            }
        )))
        inserted = true
    }
    inserted
}

func isCtorExitCheck(node: Node): Bool {
    if (node is Expr) {
        let expression = (node as Expr).getOrThrow()
        if (expression is IfExpr) {
            let ifExpr = (expression as IfExpr).getOrThrow()
            // Exact gate only: `_contract_ctor_type_enabled` contains
            // `_contract_ctor_enabled` as a substring and must not match, and neither may
            // the `throws`-violation gate `if (enabled && (violations false))`.
            return isSingleIdentifier(ifExpr.condition.toTokens(), "_contract_ctor_enabled")
        }
    }
    false
}

func isSingleIdentifier(tokens: Tokens, expected: String): Bool {
    var found = false
    for (token in tokens) {
        if (token.kind == NL) {
            continue
        }
        if (found || token.kind != IDENTIFIER || token.value != expected) {
            return false
        }
        found = true
    }
    found
}

/// Prepend the invariant check to every catch of the constructor's wrapper try: the
/// exceptional exit checks invariants first, before the contract-exception dispatch
/// and the `throws` violation checks.
///
/// The exception may also come from this constructor's own exit checks (`ensures`/`throws`
/// violation or an error while evaluating them). Such a contract violation is not an
/// exceptional exit (spec §3.3.2), so the invariants are skipped in that case. Contract
/// exceptions thrown by the business body (including nested contract-checked calls) still
/// take the exceptional-exit path, mirroring member functions.
func injectCatchInvariants(tryExpr: TryExpr, invariantTokens: Tokens): Unit {
    for (catchBlock in tryExpr.catchBlocks) {
        let prepended = ArrayList<Node>()
        prepended.add(parseExpr(quote(
            if (!(_contract_ctor_exit_failure.isSome() &&
                refEq(_contract_ctor_exit_failure.getOrThrow(), _contract_exception))) {
                $(invariantTokens)
            }
        )))
        for (existing in catchBlock.nodes) {
            prepended.add(existing)
        }
        catchBlock.nodes = prepended
    }
}
