import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

// Incremental modes share one disposable export, never the caller's checkout.
export async function runClosureModes(run) {
  const modes = process.argv.slice(2);
  assert.ok(modes.length, 'specify at least one closure mode');
  for (const mode of modes) assert.match(mode, /^[a-z0-9-]+$/);
  const checkout = fs.realpathSync(process.env.TEST_CLOSURE_SOURCE || fileURLToPath(new URL('../..', import.meta.url)));
  assert.ok(fs.existsSync(path.join(checkout, 'build.py')), 'set TEST_CLOSURE_SOURCE to a tree with build.py');
  const tmp = fs.realpathSync(os.tmpdir());
  assert.ok(tmp !== checkout && !tmp.startsWith(checkout + path.sep), 'TMPDIR must be outside the source tree');
  const base = fs.mkdtempSync(path.join(tmp, 'stdx-closure-'));
  const source = path.join(base, 'source');
  const cleanup = () => fs.rmSync(base, { recursive: true, force: true });
  const interrupt = () => process.exit(130);
  const terminate = () => process.exit(143);
  process.once('exit', cleanup);
  process.once('SIGINT', interrupt);
  process.once('SIGTERM', terminate);
  try {
    await fs.promises.cp(checkout, source, {
      recursive: true,
      filter(file) {
        const relative = path.relative(checkout, file);
        if (['.git', 'build_temp', 'build-script-cache', 'target', 'third_party'].includes(relative)) return false;
        assert.ok(!fs.lstatSync(file).isSymbolicLink(), `unexpected source symlink: ${relative}`);
        return true;
      },
    });
    for (const mode of modes) run(mode, source, base);
  } finally {
    await fs.promises.rm(base, { recursive: true, force: true });
    process.off('SIGINT', interrupt);
    process.off('SIGTERM', terminate);
    process.off('exit', cleanup);
  }
}
