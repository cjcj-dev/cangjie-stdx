# WASI 0.2 HTTP client

Use a P2-capable Cangjie SDK with the target runtime and standard library,
LLVM, and a WASI sysroot containing the generated `cjcj_network.h`,
`libcjcj-network.a` and command adapter. Put the SDK tools, native `cc`, `wasm-tools`
and Wasmtime 39 on PATH. Run from the stdx repository root.

```sh
python3 build/test_wasm_build.py
python3 build.py build -t release --target wasm32-wasip2 \
  --target-toolchain "$CANGJIE_HOME/third_party/llvm/bin" \
  --target-sysroot "$CJCJ_WASI_SYSROOT" \
  --build-args=--experimental --build-args=--enable-local-mode \
  --build-args=--cfg --build-args=local_mode_api=off
python3 build.py install --prefix "$PWD/target"
python3 tests/wasip2/run_http.py "$PWD/target/wasm32_wasip2_cjnative/static/stdx"
```

The runner uses a native mock to check a delayed 413 after the upload stream
closes, including both timeout limits. It then compiles a Cangjie component
against the installed archives, checks its outgoing-handler import, and verifies
that a host with HTTP disabled rejects it. Finally, it enables HTTP and network
access for a loopback test. Only run it with a
trusted SDK and component. The test passes `CJCJ_WASI_SYSROOT` to cjc
when set. Otherwise the compiler uses the SDK sysroot.

Build clients with `ClientBuilder().build()`. Requests use absolute HTTP or
HTTPS URLs. The host manages TLS and HTTP negotiation. WASI 0.2 does not
expose the negotiated version, so the response builder retains its HTTP/1.1
default. The client returns redirect and error statuses directly. It does
not provide server, proxy, WebSocket, custom TLS or cookie jar APIs.
Use explicit headers for credentials. Request trailers are unsupported.

Both bodies are buffered, with a limit of 64 MiB per body. Stream reads and
writes respect host backpressure. The write timeout covers connection setup
and upload after buffering. The read timeout applies to the first response
and each gap between body chunks. Both default to 15 seconds and can be
overridden per request. Closing the client prevents further sends.
