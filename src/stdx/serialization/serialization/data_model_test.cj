// Licensed under Apache-2.0 with Runtime Library Exception.

package stdx.serialization.serialization

import std.unittest.*
import std.unittest.testmacro.*

@Test
func replaceFieldAfterIndexLookup() {
    let model = DataModelStruct()
    for (i in 0..9) {
        model.add(Field("f${i}", DataModelInt(i)))
    }
    @Expect((model.get("f0") as DataModelInt).getOrThrow().getValue(), 0)
    model.getFields()[0] = Field("renamed", DataModelInt(42))
    @Expect(model.get("f0") is DataModelNull)
    @Expect((model.get("renamed") as DataModelInt).getOrThrow().getValue(), 42)
    model.add(Field("renamed", DataModelInt(99)))
    @Expect(model.getFields().size, 9)
    @Expect((model.get("renamed") as DataModelInt).getOrThrow().getValue(), 99)
}

@Test
func nestedOptionDistinguishesAbsentFromPresentNull() {
    let values: Array<Option<Option<Int64>>> = [None, Some(None), Some(Some(42))]
    for (value in values) {
        @Expect(Option<Option<Int64>>.deserialize(value.serialize()), value)
    }
    @Expect(Option<Option<Int64>>.deserialize(DataModelNull()).isNone())
}
