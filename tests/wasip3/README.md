# WASI 0.3 HTTP client (`wasm32-wasip3`)

Use a WASI 0.3-capable Cangjie SDK (`wasm32_wasip3_cjnative` runtime and
standard library), LLVM, `wasm-tools`, a WASI sysroot (SDK 25 `wasm32-wasip2`
or a `wasm32-wasip3` sysroot), native `cc`, and Wasmtime 51+ with Component
Model Async and WASI 0.3 HTTP enabled. Run from the `cangjie-stdx` repository
root.

```sh
python3 build/test_wasm_build.py
python3 build.py build -t release --target wasm32-wasip3 \
  --target-toolchain "$CANGJIE_HOME/third_party/llvm/bin" \
  --target-sysroot "$CJCJ_WASI_SYSROOT" \
  --build-args=--experimental --build-args=--enable-local-mode \
  --build-args=--cfg --build-args=local_mode_api=off
python3 build.py install --prefix "$PWD/target"
python3 tests/wasip3/run_http.py "$PWD/target/wasm32_wasip3_cjnative/static/stdx"
```

When linking a `wasm32-wasip3` application with `-lstdx.net.http`, run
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
