package stdx.chir

import std.collection.HashMap
import std.ref.{WeakRef, CleanupPolicy}
import std.sync.Mutex

// Factories without a receiver use the most recently constructed package on
// this thread. Standalone calls before the first package get a private scope.
private let activeContext = ThreadLocal<WeakRef<CHIRContext>>()

// Printed names do not distinguish homonymous definitions from different
// packages. Snapshot the caller's array and compare canonical Type identities.
internal struct TypeSignature <: Hashable & Equatable<TypeSignature> {
    private let args: Array<Type>
    private let result: ?Type
    private let varArg: Bool
    private let cFunc: Bool

    init(args: Array<Type>, result!: ?Type = None, varArg!: Bool = false, cFunc!: Bool = false) {
        this.args = args.clone()
        this.result = result
        this.varArg = varArg
        this.cFunc = cFunc
    }

    public operator func ==(other: TypeSignature): Bool {
        return args == other.args && result == other.result && varArg == other.varArg && cFunc == other.cFunc
    }

    public func hashCode(): Int64 {
        var hash = DefaultHasher()
        for (arg in args) {
            hash.write(arg.hashCode())
        }
        if (let Some(ty) <- result) {
            hash.write(ty.hashCode())
        }
        hash.write(varArg)
        hash.write(cFunc)
        return hash.finish()
    }
}

// A plugin can re-enter the compiler or throw. Neither should replace the
// caller's factory scope or leave the plugin's package rooted on its thread.
protected func preservingCHIRContext<T>(action: () -> T): T {
    let previous = activeContext.get()
    try {
        return action()
    } finally {
        activeContext.set(previous)
    }
}

internal class CHIRContext {
    let lock = Mutex()
    let boxes = HashMap<Type, BoxType>()
    let bools = HashMap<ModalInfo, BoolType>()
    let pointers = HashMap<Type, HashMap<ModalInfo, CPointerType>>()
    let cStrings = HashMap<ModalInfo, CStringType>()
    let nothings = HashMap<ModalInfo, NothingType>()
    let floats = HashMap<UInt32, HashMap<ModalInfo, FloatType>>()
    let ints = HashMap<UInt32, HashMap<ModalInfo, IntType>>()
    let rawArrays = HashMap<Type, HashMap<UInt32, HashMap<ModalInfo, RawArrayType>>>()
    let runes = HashMap<ModalInfo, RuneType>()
    let units = HashMap<ModalInfo, UnitType>()
    let vArrays = HashMap<Type, HashMap<Int64, HashMap<ModalInfo, VArrayType>>>()
    let classes = HashMap<ClassLikeDef, HashMap<TypeSignature, HashMap<ModalInfo, ClassLikeType>>>()
    let enums = HashMap<EnumDef, HashMap<TypeSignature, HashMap<ModalInfo, EnumType>>>()
    let structs = HashMap<StructDef, HashMap<TypeSignature, HashMap<ModalInfo, StructType>>>()
    let functions = HashMap<TypeSignature, HashMap<ModalInfo, FuncType>>()
    let generics = HashMap<String, HashMap<ModalInfo, GenericType>>()
    let refs = HashMap<Type, RefType>()
    let thisTypes = HashMap<ModalInfo, ThisType>()
    let tuples = HashMap<TypeSignature, HashMap<ModalInfo, TupleType>>()

    let boolLiterals = HashMap<Bool, BoolLiteral>()
    // Keyed by bits: 0.0 == -0.0 would merge two constants, and NaN never equals itself.
    let floatLiterals = HashMap<FloatType, HashMap<UInt64, FloatLiteral>>()
    let intLiterals = HashMap<IntType, HashMap<UInt64, IntLiteral>>()
    let nullLiterals = HashMap<Type, NullLiteral>()
    let runeLiterals = HashMap<Rune, RuneLiteral>()
    let stringLiterals = HashMap<Type, HashMap<String, StringLiteral>>()
    var unitLiteral: ?UnitLiteral = None
    var invalidType: ?InvalidType = None

    static func begin(): CHIRContext {
        let context = CHIRContext()
        context.activate()
        return context
    }

    func activate(): Unit {
        activeContext.set(WeakRef(this, CleanupPolicy.EAGER))
    }

    private static func active(): ?CHIRContext {
        return activeContext.get().flatMap({ weak => weak.value })
    }

    static func current(): CHIRContext {
        return active() ?? begin()
    }

    // A type or definition can outlive its turn as the active package.
    func run<T>(action: () -> T): T {
        if (let Some(current) <- active() && refEq(current, this)) {
            return action()
        }
        return preservingCHIRContext({ =>
            activate()
            action()
        })
    }

    // Protect lookup, construction and publication together, including when
    // two threads derive a type from the same existing node.
    func intern<K, V>(table: HashMap<K, V>, key: K, create: () -> V): V where K <: Hashable & Equatable<K> {
        synchronized(lock) {
            if (let Some(value) <- table.get(key)) {
                return value
            }
            let value = run(create)
            table[key] = value
            return value
        }
    }

    func intern<K, L, V>(table: HashMap<K, HashMap<L, V>>, key: K, subkey: L, create: () -> V): V
        where K <: Hashable & Equatable<K>, L <: Hashable & Equatable<L> {
        let entries = intern(table, key, { => HashMap<L, V>() })
        return intern(entries, subkey, create)
    }

    func intern<K, L, V>(table: HashMap<K, HashMap<L, HashMap<ModalInfo, V>>>, key: K, subkey: L,
        modal: ModalInfo, create: () -> V): V where K <: Hashable & Equatable<K>, L <: Hashable & Equatable<L> {
        let entries = intern(table, key, { => HashMap<L, HashMap<ModalInfo, V>>() })
        return intern(entries, subkey, modal, create)
    }
}
