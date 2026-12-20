import test from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

const read = path => readFileSync(new URL('../.github/' + path, import.meta.url), 'utf8');
const gym = read('workflows/ios-gym.yml');
const ipa = read('workflows/ios-ipa.yml');
const prealpha = read('workflows/prealpha.yml');
const action = read('actions/build-ipa/action.yml');
const manifest = JSON.parse(read('../config/release-toolchain.json'));
const runner = 'xcode-' + manifest.selected_xcode.version.split('.')[0];

function job(source, id) {
  const block = source.split(`\n  ${id}:\n`)[1]?.split(/\n  \S/, 1)[0];
  assert.ok(block, `Missing job ${id}`);
  return block;
}

function checkToolchain(block, label) {
  const commands = block.replace(/^\s*#.*$/gm, '').replace(/\\\n/g, '').replace(/\s+/g, ' ');
  assert.doesNotMatch(commands, /\/Applications\/Xcode[_-]/, `${label} hardcoded Xcode path or glob`);
  const select = commands.indexOf('python3 scripts/release/release-toolchain.py select-xcode --manifest config/release-toolchain.json');
  const activate = commands.indexOf('sudo xcode-select -s');
  const verify = commands.indexOf('python3 scripts/release/release-toolchain.py verify-env --manifest config/release-toolchain.json');
  assert.ok(select >= 0 && select < activate && activate < verify, `${label} must select, activate and verify the pinned Xcode`);
}

function checkGym(block, id) {
  const label = `ios-gym.yml ${id}`;
  assert.equal(block.match(/^    runs-on: (\S+)/m)?.[1], runner, `${label} runs-on`);
  checkToolchain(block, label);
}

test('Gym and IPA jobs use the runner and stable toolchain from the release manifest', () => {
  for (const id of ['gym', 'scorecard', 'scorecard-inprocess']) checkGym(job(gym, id), id);
  for (const [file, source, id] of [
    ['ios-ipa', ipa, 'app'],
    ['prealpha', prealpha, 'prealpha'],
    ['prealpha', prealpha, 'build-hotfix'],
  ]) {
    const block = job(source, id);
    assert.equal(block.match(/^    runs-on: (\S+)/m)?.[1], runner, `${file}.yml ${id} runs-on`);
    assert.match(block, /uses: \.\/\.github\/actions\/build-ipa\s/, `${file}.yml ${id} uses`);
  }
  checkToolchain(action, 'build-ipa/action.yml');
});

const inProcess = job(gym, 'scorecard-inprocess');
const steps = inProcess.split('\n      - ').slice(1);
const build = steps.find(step => step.includes('-derivedDataPath build/sim'));

test('Gym drift reports the job and the overridden Xcode path or runner', () => {
  checkGym(inProcess, 'scorecard-inprocess');
  const hardcoded = inProcess.replace(/.*select-xcode.*/, '          XCODE=/Applications/Xcode_99.app');
  assert.throws(() => checkGym(hardcoded, 'scorecard-inprocess'), /ios-gym.yml scorecard-inprocess hardcoded Xcode path/);
  const older = inProcess.replace(/runs-on: .*/, 'runs-on: macos-15');
  assert.throws(() => checkGym(older, 'scorecard-inprocess'), /ios-gym.yml scorecard-inprocess runs-on/);
});

test('The in-process scorecard restores and saves simulator libraries and compatible Xcode products', () => {
  const target = 'aarch64-apple-ios-sim';
  const launcher = steps.find(step => step.includes('cargo build'));
  const voice = `build/codex-voice/${target}/target/${target}/release/libpoki_codex_voice.a`;

  function cache(paths, consumer) {
    const restore = steps.find(step => step.includes('actions/cache/restore@') && step.includes(paths[0]));
    assert.ok(restore && steps.indexOf(restore) < steps.indexOf(consumer), `Restore ${paths[0]} before use`);
    const id = restore.match(/\bid: ([\w-]+)/)?.[1];
    const save = steps.find(step => step.includes('actions/cache/save@') && step.includes(`steps.${id}.outputs.cache-primary-key`));
    assert.ok(save && steps.indexOf(save) > steps.indexOf(consumer), `Save ${paths[0]} after build`);
    const pathsOf = step => step.match(/path: \|\n((?: {12}.+\n)+)/)?.[1].trim().split(/\n\s*/);
    assert.deepEqual(pathsOf(save), pathsOf(restore));
    for (const path of paths) assert.ok(pathsOf(restore).includes(path), `Missing cache path ${path}`);
    const key = restore.replace(/>-\n +/g, '').match(/\bkey: ([\s\S]+?)(?:\n {10}\S|$)/)?.[1];
    return { id, key, restore };
  }

  const rust = cache(['~/.cargo/registry', 'native/launcher/target'], launcher);
  assert.ok(rust.key.includes(target) && rust.key.includes('hashFiles(') && rust.key.includes('native/launcher/'));
  assert.ok(launcher.includes(`if: steps.${rust.id}.outputs.cache-hit != 'true'`));
  assert.ok(launcher.includes(`--target ${target}`));
  const audio = cache([voice, voice + '.sha256'], build);
  assert.ok(audio.key.includes(target) && audio.key.includes('hashFiles(') && audio.key.includes('native/codex-voice/'));
  const xcode = cache(['build/sim/Build', 'build/sim/SourcePackages', 'build/sim/ModuleCache.noindex'], build);
  const prefix = xcode.restore.match(/restore-keys: (.+)/)?.[1];
  assert.match(prefix, /^gym-.*xcode-build.*sdk-build/);
  assert.ok(xcode.key.startsWith(prefix) && xcode.key.length > prefix.length);
});

test('A failed simulator build cannot pass with a cached Poki.app', t => {
  const cwd = mkdtempSync(join(tmpdir(), 'poki-gym-'));
  t.after(() => rmSync(cwd, { recursive: true, force: true }));
  mkdirSync(join(cwd, 'build/sim/Build/Products/Debug-iphonesimulator/Poki.app'), { recursive: true });
  mkdirSync(join(cwd, 'native/ios-app/scripts'), { recursive: true });
  for (const tool of ['native/ios-app/scripts/make-assets.sh', 'brew', 'xcodegen', 'xcodebuild']) {
    const command = tool === 'xcodebuild' ? 'echo "error: fixture build failed"; exit 65' : 'exit 0';
    writeFileSync(join(cwd, tool), '#!/bin/sh\n' + command + '\n', { mode: 0o755 });
  }
  const result = spawnSync('bash', ['-e', '-c', build.split('run: |\n')[1]], {
    cwd, encoding: 'utf8', env: { PATH: `${cwd}:/usr/bin:/bin` },
  });
  assert.match(result.stdout, /fixture build failed/);
  assert.notEqual(result.status, 0, 'xcodebuild failure must fail the step');
});
