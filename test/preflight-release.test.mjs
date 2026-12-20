import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { copyFileSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join, resolve } from 'node:path';
import test from 'node:test';

const repo = resolve(import.meta.dirname, '..');
const script = 'scripts/release/preflight-release.mjs';
const beta = ['--version', '1.2.3-beta.1'];
const wall = '<!-- THANKS-WALL:START -->\n<!-- THANKS-WALL:END -->';
const setup = '2.3.4';
const members = ['core', 'cli', 'bridge', 'app'];
const lockEntry = (name, version) => `[[package]]\nname = "${name}"\nversion = "${version}"\n`;
const desktopLock = members.map(name => lockEntry(`poki-setup-${name}`, setup)).join('\n');
const launcherLock = lockEntry('launcher', '1.0.0') + 'dependencies = ["idevice"]\n' + lockEntry('idevice', '1.0.0');
const packageLock = 'desktop/app/package-lock.json';
const gym = '.github/workflows/ios-gym.yml';
const config = 'config/release-toolchain.json';

function fixture(t) {
  const root = mkdtempSync(join(tmpdir(), 'poki-release-test-'));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  function put(file, content) {
    mkdirSync(dirname(join(root, file)), { recursive: true });
    writeFileSync(join(root, file), content, { mode: 0o755 });
  }
  for (const file of [script, '.github/scripts/promotion.py', 'bin/thanks-wall.mjs', 'scripts/release/release-toolchain.py', config]) {
    mkdirSync(dirname(join(root, file)), { recursive: true });
    copyFileSync(join(repo, file), join(root, file));
  }
  put('CHANGELOG.md', '## [1.2.3-beta.1] - 2026-04-01\n- Preview\n## [1.2.3] - 2026-04-02\n- Release\n');
  put('CONTRIBUTING.md', wall);
  put('scripts/contributors.curated.json', '{}');
  put('bin/gh', `#!/bin/sh
case "$*" in
  "api repos/JosssphZhou/poki") echo '{"owner":{"login":"owner"}}' ;;
  "api --paginate --slurp "*) echo '[[]]' ;;
  *) exit 1 ;;
esac
`);
  put('desktop/app/package.json', JSON.stringify({ version: setup }));
  put('desktop/app/src-tauri/tauri.conf.json', JSON.stringify({ version: setup }));
  put(packageLock, JSON.stringify({ version: setup, packages: { '': { version: setup } } }));

  // Local-only packages exercise Cargo's real --locked behavior without a registry.
  put('desktop/Cargo.toml', `[workspace]\nmembers = ${JSON.stringify(members)}\n[workspace.package]\nversion = "${setup}"\n`);
  for (const name of members) {
    put(`desktop/${name}/Cargo.toml`, `[package]\nname = "poki-setup-${name}"\nversion.workspace = true\n`);
    put(`desktop/${name}/src/lib.rs`, '');
  }
  put('desktop/Cargo.lock', desktopLock);
  put('native/launcher/Cargo.toml', '[package]\nname = "launcher"\nversion = "1.0.0"\n[dependencies]\nidevice = { path = "../../.deps/idevice-launcher/idevice" }\n');
  put('native/launcher/src/lib.rs', '');
  put('native/launcher/Cargo.lock', launcherLock);
  put('native/launcher/tests/test.rs', '');
  put('native/patches/test.patch', '');
  put('bin/setup', '');
  put('native/launcher/fetch-idevice.sh', `#!/bin/sh
set -eu
dir=.deps/idevice-launcher/idevice
mkdir -p "$dir/src"
touch "$dir/src/lib.rs"
printf '[package]\\nname = "idevice"\\nversion = "1.0.0"\\n' > "$dir/Cargo.toml"
`);
  for (const file of ['.github/actions/build-ipa/action.yml', '.github/workflows/ios-ipa.yml',
    '.github/workflows/prealpha.yml', '.github/workflows/ios-app.yml', gym]) {
    put(file, '# Example only: /Applications/Xcode_1.0.app\nrun: echo ok\n');
  }
  function run(args, exitCode) {
    const result = spawnSync(process.execPath, [script, ...args], {
      cwd: root, encoding: 'utf8', env: { ...process.env, PATH: `${root}/bin:${process.env.PATH}` },
    });
    assert.equal(result.status, exitCode, result.stderr + result.stdout);
    return args.includes('--json') ? JSON.parse(result.stdout) : result.stdout + result.stderr;
  }
  return { root, put, run };
}

test('Beta inference passes all checks without installing idevice in the checkout', t => {
  const { root, run } = fixture(t);
  const result = run([...beta, '--setup-version', setup, '--json'], 0);
  assert.equal(result.channel, 'beta');
  assert.equal(result.ok, true);
  assert.deepEqual(result.checks.map(item => item.status), Array(5).fill('PASS'));
  assert.equal(existsSync(join(root, '.deps')), false);
});

test('Stable offline uses local dependencies and explicitly skips GitHub', t => {
  const { put, run } = fixture(t);
  put('bin/gh', '#!/bin/sh\nexit 1\n');
  put('.deps/idevice-launcher/idevice/Cargo.toml', '[package]\nname = "idevice"\nversion = "1.0.0"\n');
  put('.deps/idevice-launcher/idevice/src/lib.rs', '');
  const output = run(['--version', '1.2.3', '--channel', 'stable', '--offline'], 0);
  assert.match(output, /SKIPPED \(offline\).*Thanks wall/);
  assert.equal(output.match(/^PASS/gm).length, 4);
});

test('reports all five failures, both locks and repair commands without rewriting files', t => {
  const { root, put, run } = fixture(t);
  put('CHANGELOG.md', '## [1.2.3-beta.1]\n- Missing date\n');
  put('CONTRIBUTING.md', wall.replace('\n', '\nstale\n'));
  put('desktop/app/src-tauri/tauri.conf.json', '{"version":"1.0.0"}');
  put('desktop/Cargo.lock', desktopLock.replaceAll(setup, '1.0.0'));
  put('native/launcher/Cargo.lock', launcherLock.replace('1.0.0', '0.0.1'));
  put(gym, 'run: sudo xcode-select -s /Applications/Xcode_1.0.app\n');
  const result = run([...beta, '--channel', 'beta', '--json'], 1);
  assert.equal(result.ok, false);
  assert.deepEqual(result.checks.map(item => item.status), Array(5).fill('FAIL'));
  const failures = result.checks.flatMap(item => item.failures);
  const messages = failures.map(item => item.label + ' ' + item.error).join('\n');
  const locks = result.checks.find(item => item.name === 'Cargo locks');
  assert.deepEqual(locks.failures.map(item => item.label).sort(), ['desktop/Cargo.lock', 'native/launcher/Cargo.lock']);
  for (const text of ['YYYY-MM-DD', 'out of date', 'tauri.conf.json', ...members.map(name => `poki-setup-${name}`),
    'ios-gym.yml', 'Xcode_1.0.app']) {
    assert.ok(messages.includes(text), messages);
  }
  for (const failure of failures) assert.ok(failure.fix, failure.label);
  assert.equal(readFileSync(join(root, 'CONTRIBUTING.md'), 'utf8'), wall.replace('\n', '\nstale\n'));
  assert.equal(readFileSync(join(root, 'desktop/Cargo.lock'), 'utf8'), desktopLock.replaceAll(setup, '1.0.0'));
  assert.equal(existsSync(join(root, '.deps')), false);
});

for (const [file, content, expected] of [
  ['CHANGELOG.md', '## [1.2.3-beta.1] - 2026-02-30\n- Preview', /invalid release date/],
  ['bin/gh', '#!/bin/sh\nexit 1\n', /gh api .* failed/],
  ['CONTRIBUTING.md', wall.replace('\n', '\nstale\n'), /node bin\/thanks-wall.mjs/],
  [packageLock, JSON.stringify({ version: setup, packages: { '': { version: '0.0.1' } } }), /packages\[""\]/],
  ['native/launcher/Cargo.lock', launcherLock.replace('1.0.0', '0.1.0'), /native\/launcher\/Cargo.lock/],
  [config, '{"schema":1}', /selected_xcode/],
]) {
  test(`a single problem in ${file} blocks release`, t => {
    const { put, run } = fixture(t);
    put(file, content);
    const output = run(beta, 1);
    assert.equal(output.match(/^FAIL/gm).length, 1);
    assert.match(output, expected);
    assert.match(output, /Fix: /);
  });
}

test('a consistent Setup release must still match the requested version', t => {
  const { run } = fixture(t);
  const output = run([...beta, '--setup-version', '2.3.5'], 1);
  assert.match(output, /desktop\/Cargo.toml: Expected 2.3.5, found 2.3.4/);
  assert.match(output, /desktop\/app\/package.json: Expected 2.3.5/);
  assert.match(output, /desktop\/app\/package-lock.json: Expected 2.3.5/);
});

test('offline without idevice reports how to prepare it and leaves the checkout alone', t => {
  const { root, run } = fixture(t);
  const output = run([...beta, '--offline'], 1);
  assert.match(output, /Missing .deps\/idevice-launcher/);
  assert.match(output, /native\/launcher\/fetch-idevice.sh/);
  assert.equal(existsSync(join(root, '.deps')), false);
});

test('rejects invalid versions, channels and options with exit code 2', t => {
  const { run } = fixture(t);
  for (const args of [[], ['--version', '1.2'], [...beta, '--channel', 'stable'], [...beta, '--setup-version', 'v1'], [...beta, '--unknown']]) {
    assert.ok(run([...args, '--json'], 2).error);
  }
});
