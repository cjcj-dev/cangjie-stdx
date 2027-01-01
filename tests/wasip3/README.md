# WASI 0.3 HTTP client (`wasm32-wasip3`)

Use a Cangjie SDK with the `wasm32_wasip3_cjnative` standard library and
an async runtime with waitable-set support (`CJW_WASIP3=ON` for the CMake
runtime), LLVM, `wasm-tools`, a WASI sysroot (SDK 25 `wasm32-wasip2`
or a `wasm32-wasip3` sysroot), native `cc`, and Wasmtime 51+ with Component
Model Async and WASI 0.3 HTTP enabled. Run from the `cangjie-stdx` repository
root.

```sh
cjpm build --target wasm32-wasip3
python3 tests/wasip3/run_http.py "$PWD/target/wasm32_wasip3_cjnative/static/stdx"
```

If the compiler does not wire HTTP imports when linking with `-lstdx.net.http`, run
`python3 src/wasip3/net/http/wire_component.py app.wasm` to append the
`wasi:http/types@0.3.0` and `wasi:http/client@0.3.0` Component Model Async
imports onto the emitted component, then run it with:

```sh
wasmtime run -W exceptions=y -W component-model-async=y -S p3=y -S http=y app.wasm
```

`Client.send` uses WASI 0.3 `request.new`, `stream<u8>` streaming request/response
bodies, async `wasi:http/client@0.3.0#send`, `response.consume-body`, and
`future<result<option<trailers>, error-code>>` bridged through `CjWasmWasip3`'s
shared `waitable-set`, allowing multiple `spawn` fibers to execute concurrent
HTTP requests simultaneously.
