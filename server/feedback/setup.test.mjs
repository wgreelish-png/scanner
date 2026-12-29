import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, mkdirSync, writeFileSync, copyFileSync, readFileSync, existsSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { spawnSync } from 'node:child_process';

// Run the real helper in a temporary checkout, with no login or external calls.
function run(t, { isPrivate = true, url = 'https://pokeden-feedback.my-team.workers.dev' } = {}) {
  const root = mkdtempSync(join(tmpdir(), 'feedback-setup-'));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  mkdirSync(join(root, 'Config'));
  mkdirSync(join(root, 'server/feedback'), { recursive: true });
  copyFileSync(new URL('setup.sh', import.meta.url), join(root, 'server/feedback/setup.sh'));
  writeFileSync(join(root, 'gh'), [
    '#!/bin/bash', 'echo "gh $*" >> calls', 'case "$*" in',
    '  "auth status "*|"project list "*|"project edit "*|"project link "*) exit 0 ;;',
    '  "api user "*) echo tester ;;',
    '  "repo view "*"--json visibility") exit 1 ;;',
    '  "repo create tester/PokeDen-Feedback --private --add-readme") exit 0 ;;',
    '  "api --method PUT "*) exit 0 ;;',
    '  "repo view "*) echo "$PRIVATE" ;;',
    '  "api repos/"*|"project view "*) echo false ;;',
    '  "project create "*) echo 42 ;;',
    '  *) echo "Unexpected GitHub command" >&2; exit 2 ;;', 'esac'
  ].join('\n'), { mode: 0o700 });
  writeFileSync(join(root, 'npx'), [
    '#!/bin/bash', 'echo "npx $*" >> calls',
    'if [[ "$*" == *"secret put GITHUB_REPOSITORY" ]]; then [[ "$(cat)" == "tester/PokeDen-Feedback" ]] || exit 2; fi'
  ].join('\n'), { mode: 0o700 });
  const result = spawnSync('bash', ['server/feedback/setup.sh'], {
    cwd: root, encoding: 'utf8', env: { PATH: root + ':' + process.env.PATH, PRIVATE: String(isPrivate) },
    input: 'y\n' + url + '\ny\n'
  });
  const config = join(root, 'Config/Feedback.local.xcconfig');
  return { result, config: existsSync(config) && readFileSync(config, 'utf8'),
           calls: readFileSync(join(root, 'server/feedback/calls'), 'utf8') };
}

test('guided setup keeps secrets on the service and links a private project', t => {
  const { result, config, calls } = run(t);
  assert.equal(result.status, 0, result.stderr);
  assert.equal(config, 'POKEDEN_FEEDBACK_HOST = pokeden-feedback.my-team.workers.dev\n');
  assert.match(calls, /secret put GITHUB_TOKEN\n/);
  assert.match(calls, /project edit 42 --owner tester --visibility PRIVATE/);
  assert.match(calls, /project link 42 --owner tester --repo PokeDen-Feedback/);
});

test('guided setup refuses public inboxes before deployment, and rejects untrusted URLs', t => {
  const { result, config, calls } = run(t, { isPrivate: false });
  assert.notEqual(result.status, 0);
  assert.equal(config, false);
  assert.doesNotMatch(calls, /npx /);
  const invalid = run(t, { url: 'https://pokeden-feedback.foo.workers.dev.example.org' });
  assert.notEqual(invalid.result.status, 0);
  assert.equal(invalid.config, false);
});
