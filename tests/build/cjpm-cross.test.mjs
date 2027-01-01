// Exercise the compiled hook on Linux. Record link commands without requiring Xcode or MinGW.
import assert from 'node:assert/strict';
import { execFileSync, spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';

const sdk = process.env.CANGJIE_HOME;
const source = fileURLToPath(new URL('../../build.cj', import.meta.url));

test('cross staging selects target archives and scopes the fuzz exception', {
  skip: process.platform !== 'linux' || !sdk,
}, t => {
  const cwd = fs.mkdtempSync(path.join(os.tmpdir(), 'stdx-cross-'));
  t.after(() => fs.rmSync(cwd, { recursive: true, force: true }));
  const hook = path.join(cwd, 'hook');
  execFileSync(path.join(sdk, 'bin/cjc'), [source, '-o', hook], { cwd });
  function put(file, data = '') {
    const dest = path.join(cwd, file);
    fs.mkdirSync(path.dirname(dest), { recursive: true });
    fs.writeFileSync(dest, data, { mode: 0o755 });
    return dest;
  }
  const recorder = put('recorder', `#!${process.execPath}
const fs = require('node:fs');
const args = process.argv.slice(2);
if (args[0] === '--version') console.log('clang');
else if (args.includes('--package')) {
  const out = args[args.indexOf('-o') + 1];
  fs.writeFileSync(out.replace(/libstdx\\.(.*)\\.(dylib|so)$/, 'stdx.aspect_cj.plugins.$1.cjo'), 'plugin');
} else fs.appendFileSync('links', JSON.stringify(args) + '\\n');
`);
  const env = { ...process.env, STDX_CC: recorder, STDX_CXX: recorder, CJPM_CJC: recorder,
    CJPM_SDK_ROOT: cwd, STDX_TARGET_DIR: 'out', STDX_NATIVE_ONLY: '0',
    STDX_AR: path.join(sdk, 'third_party/llvm/bin/llvm-ar'), STDX_TARGET: 'x86_64-w64-mingw32' };
  const post = () => execFileSync(hook, ['post-build'], { cwd, env });
  const windows = 'out/windows_x86_64_cjnative/static/stdx';
  for (const name of ['libstdx.fuzz.a', 'stdx.fuzz.cjo']) {
    put(`out/${env.STDX_TARGET}/release/stdx/${name}`);
    put(`${windows}/${name}`);
  }
  post();
  assert.deepEqual(fs.readdirSync(path.join(cwd, windows)), []);
  assert.ok(!fs.existsSync(path.join(cwd, 'links')));

  const tuple = 'darwin_aarch64_cjnative';
  const native = 'build-script-cache/native/' + tuple;
  const archive = '!<arch>\n';
  env.STDX_TARGET = 'aarch64-apple-darwin';
  env.STDX_DARWIN_LD = '/tools/ld64.lld-19';
  env.STDX_DARWIN_RT = '/compiler rt/libclang_rt.osx.a';
  put(`runtime/lib/${tuple}/libcangjie-runtime.dylib`);
  for (const name of ['fuzz', 'syntax']) put(`out/${env.STDX_TARGET}/release/stdx/libstdx.${name}.a`, archive);
  const openssl = ['cangjie-dynamicLoader-opensslFFI', 'stdx.crypto.keysFFI', 'stdx.crypto.x509FFI', 'stdx.net.tlsFFI'];
  for (const name of openssl) {
    put(`${native}/static-strong/lib${name}.a`, archive);
    put(`${native}/dynamic/lib${name}.dylib`);
  }
  for (const name of [...openssl, ...['compress.tar', 'compress.zlib', 'encoding.json', 'encoding.json.stream',
    'syntax', 'fuzz'].map(n => `stdx.${n}FFI`)]) put(`${native}/static/lib${name}.a`, archive);
  const privateLib = `build-script-cache/flatbuffers-private/${env.STDX_TARGET}/flatbuffers/libflatbuffers.a`;
  const member = put('guest.o', 'target member');
  execFileSync(env.STDX_AR, ['rcs', put(privateLib, archive), member], { cwd });
  post();
  const links = fs.readFileSync(path.join(cwd, 'links'), 'utf8').trim().split('\n').map(JSON.parse);
  assert.equal(links.length, 2);
  for (const args of links) {
    const fuzz = args[args.indexOf('-o') + 1].endsWith('libstdx.fuzz.dylib');
    assert.equal(args.includes('-Wl,-undefined,dynamic_lookup'), fuzz);
    assert.equal(args.includes('-lstdx.fuzzFFI'), fuzz);
    assert.ok(args.includes('--ld-path=' + env.STDX_DARWIN_LD));
    assert.equal(args.filter(a => a === env.STDX_DARWIN_RT).length, 1);
    assert.ok(!args.some(a => /clang_rt[-.]builtins/.test(a)));
  }
  const installed = `out/${tuple}/static/stdx/libstdx.syntax.a`;
  const members = () => execFileSync(env.STDX_AR, ['t', installed], { cwd, encoding: 'utf8' }).trim();
  assert.equal(members(), 'guest.o');
  const linux = 'linux_aarch64_cjnative';
  env.STDX_TARGET = 'aarch64-unknown-linux-gnu';
  put(`runtime/lib/${linux}/libcangjie-runtime.so`);
  put(`out/${env.STDX_TARGET}/release/stdx/libstdx.actors.a`, archive);
  const linuxNative = `build-script-cache/native/${linux}`;
  fs.cpSync(path.join(cwd, native), path.join(cwd, linuxNative), { recursive: true });
  for (const name of openssl) put(`${linuxNative}/dynamic/lib${name}.so`);
  for (const file of [null, 'libclang_rt.builtins.a', 'libclang_rt-builtins.a']) {
    const builtins = file && put(`lib/${linux}/${file}`, archive);
    fs.unlinkSync(path.join(cwd, 'links'));
    post();
    const args = JSON.parse(fs.readFileSync(path.join(cwd, 'links'), 'utf8'));
    assert.deepEqual(args.filter(a => /clang_rt[-.]builtins/.test(a)), builtins ? [builtins] : []);
  }
  env.STDX_TARGET = 'aarch64-apple-darwin';
  fs.unlinkSync(path.join(cwd, native, 'static-strong/libstdx.net.tlsFFI.a'));
  const missing = spawnSync(hook, ['post-build'], { cwd, env, encoding: 'utf8' });
  assert.equal(missing.status, 1);
  assert.match(missing.stderr, /missing required FFI: .*static-strong/);
  assert.equal(members(), 'guest.o');
});
