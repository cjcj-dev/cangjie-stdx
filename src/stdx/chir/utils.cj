/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.chir

import std.collection.*

// A required CHIR edge of the wrong type fails like an absent Option, not a CHIR validation error.
internal func requireAs<T>(value: Any): T {
    (value as T) ?? throw NoneValueException()
}

internal func assert(condition: Bool, message: String): Unit {
    if (!condition) {
        throw CHIRException(message)
    }
}

internal func calculateFunctionInstType(f: Function, instantiateTypes: ArrayList<Type>): Type {
    var replaceTable = HashMap<GenericType, Type>()
    var parentArgCount: Int64 = 0
    if (let Some(parentDef) <- f.declaredParent) {
        let tmpTypeArgs = parentDef.ty.typeArgs
        parentArgCount = tmpTypeArgs.size
        for (index in 0..parentArgCount) {
            let ty = tmpTypeArgs[index]
            if (ty.isGenericRelated()) {
                assert(ty.calculateGeneric2InstTypeMapImpl(instantiateTypes[index], replaceTable), "Failed to calculate the generic type to instantiated type mapping.")
            }
        }
    }
    let funcGenericTypeParams = f.genericTypeParams
    for (i in 0..funcGenericTypeParams.size) {
        let ty = funcGenericTypeParams[i]
        replaceTable.add(ty, instantiateTypes[i + parentArgCount])
    }
    return getInstType(f.ty, replaceTable)
}

internal func createNewTypeWithArgs(oldType: Type, newTypeArgs: ArrayList<Type>): Type {
    if (newTypeArgs.isEmpty()) {
        return oldType
    }
    return match (oldType) {
        case _: TupleType => TupleType.get(newTypeArgs.toArray())
        case st: StructType => StructType.get(st.structDef, newTypeArgs.toArray())
        case ct: ClassLikeType => ClassLikeType.get(ct.classLikeDef, newTypeArgs.toArray())
        case et: EnumType => EnumType.get(et.enumDef, newTypeArgs.toArray())
        case ft: FuncType =>
            let paramTypes = newTypeArgs[0..(newTypeArgs.size - 1)]
            FuncType.get(paramTypes.toArray(), newTypeArgs[newTypeArgs.size - 1], varArg: ft.hasVarArg, cFunc: ft.isCFunc)
        case _: RefType => RefType.get(newTypeArgs[0])
        case _: BoxType => BoxType.get(newTypeArgs[0])
        case _: CPointerType => CPointerType.get(newTypeArgs[0])
        case rt: RawArrayType => RawArrayType.get(newTypeArgs[0], rt.dims)
        case vt: VArrayType => VArrayType.get(newTypeArgs[0], vt.size)
        case _ =>
            throw CHIRException("Type '${oldType.toString()}' does not have type arguments.")
    }
}

internal func getAllInstantiatedParentTypes(cur: ClassLikeType, parentTypes: ArrayList<ClassLikeType>, visited: ArrayList<(Type, Type)>): Unit {
    if (parentTypes.contains(cur)) {
        return
    }
    parentTypes.add(cur)
    for (p in cur.getImplementedInterfaceTypes(visited: visited)) {
        getAllInstantiatedParentTypes(p, parentTypes, visited)
    }
    if (cur.hasSuperClassType()) {
        getAllInstantiatedParentTypes(cur.getSuperClassType(), parentTypes, visited)
    }
}

internal func getEnumSelectorType(def: EnumDef): TypeKind {
    if (isOptionLike(def)) {
        return TypeKind.`Bool`
    }
    return TypeKind.`UInt32`
}

internal func getFieldOfType(baseTy: Type, path: ArrayList<Int64>): Type {
    var resType = baseTy
    for (i in path) {
        resType = getFieldOfTypeImpl(resType, i)
    }
    return resType
}

internal func getFieldOfType(baseTy: Type, fieldNames: ArrayList<String>): Type {
    var resType = baseTy
    for (name in fieldNames) {
        resType = getFieldOfTypeImpl(resType, name)
    }
    return resType
}

private func getFieldOfTypeImpl(baseTy: Type, index: Int64): Type {
    if (baseTy.isRefType()) {
        return getFieldOfTypeImpl(baseTy.stripAllRefs(), index)
    } else if (let Some(tt) <- (baseTy as TupleType)) {
        return tt.elementTypes[index]
    } else if (let Some(et) <- (baseTy as EnumType)) {
        assert(index == 0, "Enum type field index must be 0.")
        if (getEnumSelectorType(et.enumDef) == TypeKind.`Bool`) {
            return BoolType.get()
        }
        return IntType.getUInt32()
    } else if (let Some(ct) <- (baseTy as CustomType)) {
        // only struct type and class type have member variables
        let memberVarTypes = ct.getInstantiatedMemberVarTypes()
        assert(memberVarTypes.size > index, "Member variable index is out of range.")
        return memberVarTypes[index]
    } else if (let Some(rat) <- (baseTy as RawArrayType)) {
        return rat.elementType
    }
    throw CHIRException("Invalid type '${baseTy.toString()}'.")
}

private func getFieldOfTypeImpl(baseTy: Type, name: String): Type {
    if (baseTy.isRefType()) {
        return getFieldOfTypeImpl(baseTy.stripAllRefs(), name)
    } else if (let Some(ct) <- (baseTy as CustomType)) {
        // only struct type and class type have member variables
        return ct.getMemberVarInstantiatedType(name)
    }
    throw CHIRException("Invalid type '${baseTy.toString()}'.")
}

internal func getInstMapFromCurDefAndExDefToCurType(curType: CustomType): HashMap<GenericType, Type> {
    let (res, instMap) = curType.def.ty.calculateGeneric2InstTypeMap(curType)
    assert(res, "Failed to calculate the generic-to-instantiated type mapping.")
    for (exDef in curType.def.extends) {
        // maybe we can meet `extend<T> A<B<T>> {}`, and `curType` is A<Int32>, then ignore this def,
        // so not need to check `res`
        let (_, tempTable) = exDef.extendedType.calculateGeneric2InstTypeMap(curType)
        instMap.add(all: tempTable)
    }
    return instMap
}

internal func getInstParentCustomTypeOfCallee(v: Value, funcCallCtx: FuncCallContext): ?Type {
    if (!v.isFunction()) {
        return None  // call a lambda
    }
    let f = requireAs<Function>(v)
    if (!f.isMemberMethod()) {
        return None  // global function
    }
    var parentDef = f.declaredParent.getOrThrow()
    let objType = funcCallCtx._objType ?? return parentDef.ty  // implicit `this`
    if (!parentDef.ty.isBuiltinType() && parentDef.isExtend()) {
        parentDef = requireAs<CustomType>(parentDef.ty).def
    }
    let derefThisType = objType.stripAllRefs()
    let typeAndDefIsEquivalent = { ty: CustomType, def: CustomTypeDef =>
        /**
         * 1. def equals def, maybe `def` is generic, `type` is instantiated
         * 2. type equals type, maybe `def` is instantiated
         */
        return ty.def == def || ty == def.ty
    }
    if (let Some(custom) <- (derefThisType as CustomType) && typeAndDefIsEquivalent(custom, parentDef)) {
        /**
         * 1. a function declared in generic custom type def, is called by instantiated custom type
         *  class A<T> {
         *      func foo() {}
         *  }
         *  A<Bool>.foo()  // `thisType` is A<Bool>, `foo`'s parent def is A<T>
         *
         * 2. a function declared in instantiated custom type def, is called by instantiated custom type
         *  class A<T> {
         *      func foo() {}
         *  }
         *  class A_Bool {  // A<T> is instantiated by Bool
         *      func foo_Bool() {}
         *  }
         *  A<Bool>.foo_Bool()  // `thisType` is A<Bool>, `foo`'s parent def is A_Bool
         */
        return derefThisType
    } else if (derefThisType.isBuiltinType() && derefThisType._kind == parentDef.ty._kind) {
        // we should compare type pointer, but CPointer<T> is generic type, so we have to compare type kind
        return derefThisType
    } else {
        /**
         * a function declared in parent def, but called by sub type, then we need to compute instantiated parent type
         * 1. a function declared in generic custom type def, is called by instantiated sub custom type
         *  interface A<T> {
         *      func foo() {}
         *  }
         *  class B<T> <: A<T> {}
         *  B<Bool>.foo()  // `thisType` is B<Bool>, `foo`'s parent def is A<T>, then parent type is A<Bool>
         *
         * 2. a function declared in instantiated custom type def, is called by instantiated sub custom type
         *  interface A<T> {
         *      func foo() {}
         *  }
         *  class B<T> <: A<T> {}
         *  interface A_Bool {
         *      func foo_Bool() {}
         *  }
         *  class B_Bool <: A_Bool {}
         *  B<Bool>.foo_Bool()  // `thisType` is B<Bool>, `foo`'s parent def is A_Bool, then parent type is A<Bool>
         *
         * 3. sub class inherit the same parent class more than once with different instantiated type
         *  interface A<T> {
         *      func foo(a: T) {}
         *  }
         *  class B <: A<Bool> & A<Int64> {}
         *  B().foo(1)  // `thisType` is B<Bool>, `foo`'s parent def is A<T>, then parent type is A<Int64>
         */
        let allParentTypes = if (derefThisType.isBuiltinType()) {
            requireAs<BuiltinType>(derefThisType).getSuperTypesRecusively()
        } else {
            requireAs<CustomType>(derefThisType).getSuperTypesRecusively()
        }
        var matchedTypes = ArrayList<ClassLikeType>()
        for (parentType in allParentTypes) {
            if (typeAndDefIsEquivalent(parentType, parentDef)) {
                matchedTypes.add(parentType)
            }
        }
        assert(!matchedTypes.isEmpty(), "No matching parent type was found.")
        return getInstParentType(matchedTypes.toArray(), f, funcCallCtx.args)
    }
}

internal func getInstParentType(candidate: Array<ClassLikeType>, f: Function, args: Array<Value>): ClassLikeType {
    if (candidate.size == 1) {
        return candidate[0]
    }
    let offset = if (f.isStatic()) { 0 } else { 1 }
    let argTypes = ArrayList<Type>(args.size - offset, { i => args[i + offset].ty })
    let paramTypes = ArrayList<Type>.of(f.funcType.paramTypes)
    if (f.isStatic()) {
        paramTypes.remove(at: 0)
    }
    assert(argTypes.size == paramTypes.size, "Argument type and parameter type counts do not match.")
    for (p in candidate) {
        let (res, instMap) = p.def.ty.calculateGeneric2InstTypeMap(p)
        assert(res, "Failed to calculate the generic-to-instantiated type mapping.")
        var argTypeMatched = true
        for (i in 0..paramTypes.size) {
            let instType = getInstType(paramTypes[i], instMap)
            if (!paramTypeIsEquivalent(instType, argTypes[i])) {
                argTypeMatched = false
                break
            }
        }
        if (argTypeMatched) {
            return p
        }
    }
    throw CHIRException("No matching parent type was found.")
}

internal func getInstType(genericType: Type, f: Value, funcCallCtx: FuncCallContext): Type {
    if (!genericType.isGenericRelated()) {
        return genericType
    }
    let genericTypeParams: Array<GenericType>
    if (let Some(lv) <- (f as LocalVar)) {
        genericTypeParams = requireAs<Lambda>(lv.expr).genericTypeParams
    } else if (let Some(tempFunc) <- (f as Function)) {
        genericTypeParams = tempFunc.genericTypeParams
    } else {
        // maybe parameter or something else
        return genericType
    }

    if (genericTypeParams.size != funcCallCtx.instTypeArgs.size) {
        throw CHIRException("Instantiation failed in getInstType: generic type parameter count '${genericTypeParams.size}' does not match instantiated argument count '${funcCallCtx.instTypeArgs.size}'.")
    }
    var replaceTable: HashMap<GenericType, Type> = HashMap<GenericType, Type>()
    let instParentType = getInstParentCustomTypeOfCallee(f, funcCallCtx)
    if (let Some(parentTy) <- instParentType) {
        if (let Some(ct) <- (parentTy as CustomType)) {
            replaceTable = getInstMapFromCurDefAndExDefToCurType(ct)
        }
    }
    for (i in 0..genericTypeParams.size) {
        let genericTypeParam = genericTypeParams[i]
        let instType = funcCallCtx.instTypeArgs[i]
        replaceTable.add(genericTypeParam, instType)
    }
    return getInstType(genericType, replaceTable)
}

internal func getInstType(genericType: Type, replaceTable: HashMap<GenericType, Type>): Type {
    if (!genericType.isGenericRelated()) {
        return genericType
    }
    if (let Some(param) <- (genericType as GenericType)) {
        return replaceTable.get(param) ?? genericType
    }
    var newTypeArgs: ArrayList<Type> = ArrayList<Type>()
    for (arg in genericType.typeArgs) {
        newTypeArgs.add(getInstType(arg, replaceTable))
    }
    return createNewTypeWithArgs(genericType, newTypeArgs)
}

internal func isOptionLike(def: EnumDef): Bool {
    if (!def.isExhaustive) {
        return false
    }
    let ctors = def.constructors
    if (ctors.size != 2) {
        return false
    }
    // `enum EA { A(xxx) | B }` or `enum EA { A | B(xxx) }`
    return ctors[0].funcType.paramTypes.size + ctors[1].funcType.paramTypes.size == 1
}

internal func meetClosureType(subType: Type, parentType: Type): Bool {
    return subType.isClosureInstBaseType() && parentType.isClosureGenericBaseType() &&
        requireAs<ClassLikeType>(subType).classLikeDef.superClass.getOrThrow() == parentType
}

internal func paramTypeIsEquivalent(paramType: Type, argType: Type): Bool {
    if (paramType == argType) {
        return true
    }
    // `NothingType` is any type's sub type, so it's equivalent to any type
    if (argType.isNothingType()) {
        return true
    }
    if (paramType.isBoxRefTypeOf(argType) || argType.isBoxRefTypeOf(paramType)) {
        return true
    }
    return meetClosureType(argType.stripAllRefs(), paramType.stripAllRefs())
}

internal func overflowStrategyPrefix(strategy: OverflowStrategy): String {
    return match (strategy) {
        case OverflowStrategy.NA => ""
        case OverflowStrategy.Wrapping => "&"
        case OverflowStrategy.Throwing => "~"
        case OverflowStrategy.Saturating => "%"
        case _ => throw CHIRException("Unsupported OverflowStrategy.")
    }
}

internal func updateLocalVarIdAndHashCode(v: LocalVar): Unit {
    if (v._identifier.isEmpty()) {
        let id = LOCAL_VAR_PREFIX + v.topLevelFunc.generateLocalId().toString()
        v._identifier = id
        v._hashCode = v.calculateHashCode()
    }
}

// Same rule as AST2CHIR AddRefIfFuncIsMutOrClass: a class or raw-array receiver,
// and a mut or constructor callee, is passed as a reference.
public func addRefIfFuncIsMutOrClass(thisType: Type, callee: Function): Type {
    if (thisType.isRefType()) {
        return thisType
    }
    if (thisType.isClassLikeType() || thisType.isRawArrayType() || callee.isMut() || callee.isClassConstructor() || callee.isStructConstructor()) {
        return RefType.get(thisType)
    }
    return thisType
}

extend<T> Array<T> {
    internal func mapTo<R>(f: (T) -> R): Array<R> {
        var result = ArrayList<R>()
        for (i in this) {
            result.add(f(i))
        }
        return result.toArray()
    }
}

extend<T> ArrayList<T> {
    internal func mapTo<R>(f: (T) -> R): ArrayList<R> {
        var result = ArrayList<R>()
        for (i in this) {
            result.add(f(i))
        }
        return result
    }
}
