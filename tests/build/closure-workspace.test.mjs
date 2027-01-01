import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';

for (const runner of ['host', 'launcher']) {
  test(`${runner} closure keeps failed builds inside its scratch export`, t => {
    const root = fs.mkdtempSync(path.join(os.tmpdir(), 'closure-test-'));
    t.after(() => fs.rmSync(root, { recursive: true, force: true }));
    const source = path.join(root, 'checkout');
    const tmp = path.join(root, 'tmp');
    for (const dir of [source, tmp, path.join(root, 'zlib')]) fs.mkdirSync(dir);
    fs.writeFileSync(path.join(source, 'CMakeLists.txt'), '# original');
    fs.writeFileSync(path.join(source, 'build.py'), 'raise SystemExit(42)\n');
    fs.writeFileSync(path.join(root, 'consumer.cj'), 'original');
    const script = fileURLToPath(new URL(`./${runner}-closure.test.mjs`, import.meta.url));
    const result = spawnSync(process.execPath, [script, 'normal'], {
      cwd: root, encoding: 'utf8',
      env: { ...process.env, TMPDIR: tmp, TEST_CLOSURE_SOURCE: source, TEST_EXEC_SDK: root,
        TEST_HOST_SDK: root, TEST_TARGET_SDK: root, TEST_STDX_DEPENDENCIES: root, TEST_DEPS: root },
    });
    assert.equal(result.status, 1, result.stderr);
    const command = JSON.parse(result.stdout.trim());
    assert.equal(command.rc, 42);
    assert.ok(command.argv[1].startsWith(tmp + path.sep));
    assert.equal(fs.readFileSync(path.join(source, 'CMakeLists.txt'), 'utf8'), '# original');
    assert.equal(fs.readFileSync(path.join(root, 'consumer.cj'), 'utf8'), 'original');
    assert.deepEqual(fs.readdirSync(source).sort(), ['CMakeLists.txt', 'build.py']);
    assert.deepEqual(fs.readdirSync(root).sort(), ['checkout', 'consumer.cj', 'tmp', 'zlib']);
    assert.deepEqual(fs.readdirSync(tmp), []);
  });
}
