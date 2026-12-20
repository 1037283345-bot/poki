import test from 'node:test';
import assert from 'node:assert/strict';
import { createHash, generateKeyPairSync } from 'node:crypto';
import { execFileSync, spawnSync } from 'node:child_process';
import { existsSync, mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { delimiter, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const script = fileURLToPath(new URL('../scripts/release/sync-desktop-release.mjs', import.meta.url));
const mirror = fileURLToPath(new URL('../scripts/release/publish-r2.mjs', import.meta.url));
const tag = 'desktop-v0.2.12';
const mac = 'PokiSetup-0.2.12-1-macos.dmg';
const windows = 'PokiSetup-0.2.12-1-windows-x64-setup.exe';
const sums = 'SHA256SUMS-desktop.txt';
const rolling = ['app-prealpha-latest', 'ios-prealpha-latest', 'app-alpha-latest', 'ios-alpha-latest'];
const phone = ['Poki-0.5.6-17.ipa', 'Poki-external-0.5.6-17.ipa', 'Poki-signing.zip', 'poki-relay-worker.js', 'SHA256SUMS'];
const old = ['PokiSetup-0.2.11-7-macos.dmg', 'PokiSetup-0.2.11-7-windows-x64-setup.exe', 'PokiSetup-0.2.9-macos.dmg'];
const hash = bytes => createHash('sha256').update(bytes).digest('hex');
const read = file => JSON.parse(readFileSync(file, 'utf8'));

// Model the remote state across CLI invocations, including GitHub's independent
// upload digests and asset IDs. Never use the runner's gh or credentials.
const stub = String.raw`#!/usr/bin/env node
const fs = require('node:fs');
const path = require('node:path');
const { createHash } = require('node:crypto');
const state = JSON.parse(fs.readFileSync('remote.json'));
const [group, cmd, ref, ...args] = process.argv.slice(2);
const release = state.releases[ref];
const fail = message => { console.error(message); process.exit(1); };
const print = obj => console.log(JSON.stringify(obj));
const save = event => {
  state.writes.push(event);
  fs.writeFileSync('remote.json', JSON.stringify(state));
};
if (group === 'api' && cmd.includes('/actions/workflows/')) {
  const url = new URL(cmd, 'https://api.github.com/');
  const name = url.pathname.split('/').at(-2);
  const run = state.runs.find(r => r.path.endsWith('/' + name));
  print({ workflow_runs: run && run.head_sha === url.searchParams.get('head_sha') ? [run] : [] });
} else if (group === 'run' && cmd === 'download') {
  const artifact = state.artifacts[ref];
  if (!artifact || args[args.indexOf('--name') + 1] !== artifact.name) fail('wrong artifact');
  const dir = args[args.indexOf('--dir') + 1];
  fs.mkdirSync(dir);
  for (const [name, bytes] of Object.entries(artifact.files)) fs.writeFileSync(path.join(dir, name), bytes);
} else if (group === 'api' && ref === '-X' && args[0] === 'DELETE') {
  const owner = Object.values(state.releases).find(r => r.assets.some(a => a.apiUrl.endsWith(cmd)));
  if (!owner) fail('unknown asset');
  owner.assets = owner.assets.filter(a => !a.apiUrl.endsWith(cmd));
  save(['delete', owner.tagName, cmd]);
} else if (group === 'api' && ref === '-X' && args[0] === 'PATCH') {
  const asset = Object.values(state.releases).flatMap(r => r.assets).find(a => a.apiUrl.endsWith(cmd));
  const name = args[2].slice(5);
  if (state.releases[state.failSwitch]?.assets.includes(asset) && name === 'SHA256SUMS-desktop.txt' && asset.name.includes('.next-')) fail('rename failed');
  asset.name = name;
  save(['rename', name]);
} else if (group === 'release' && cmd === 'view') {
  if (state.denied === ref) fail('HTTP 403');
  if (!release) fail('release not found');
  print(release);
} else if (group === 'release' && cmd === 'create') {
  if (release) fail('duplicate release');
  state.releases[ref] = { tagName: ref, isDraft: args.includes('--draft'), isPrerelease: args.includes('--prerelease'), assets: [] };
  save([cmd, ref, ...args]);
} else if (group === 'release' && cmd === 'upload') {
  for (const file of args) {
    const name = path.basename(file);
    if (release.assets.some(a => a.name === name)) fail('duplicate asset');
    const bytes = fs.readFileSync(file);
    const digest = 'sha256:' + createHash('sha256').update(bytes).digest('hex');
    release.assets.push({ name, size: bytes.length, state: 'uploaded', digest: state.corrupt === ref ? 'sha256:bad' : digest,
      apiUrl: 'https://api.github.com/repos/JosssphZhou/poki/releases/assets/' + ++state.id });
    if (state.failUpload === ref) {
      save([cmd, ref, name]);
      fail('partial upload');
    }
  }
  save([cmd, ref, ...args.map(file => path.basename(file))]);
} else if (group === 'release' && cmd === 'edit') {
  release.isDraft = !args.includes('--draft=false');
  release.isPrerelease = args.includes('--prerelease');
  save([cmd, ref, ...args]);
} else if (group === 'release' && cmd === 'delete-asset') {
  release.assets = release.assets.filter(a => a.name !== args[0]);
  save([cmd, ref, args[0]]);
} else fail('unexpected gh command');
`;

function fixture(t) {
  const cwd = mkdtempSync(join(tmpdir(), 'setup-sync-'));
  t.after(() => rmSync(cwd, { recursive: true, force: true }));
  const git = (...args) => execFileSync('git', args, { cwd, encoding: 'utf8' }).trim();
  git('init', '-q');
  git('-c', 'user.name=Fixture', '-c', 'user.email=fixture@example.invalid', '-c', 'commit.gpgSign=false',
    'commit', '--allow-empty', '-qm', 'Build');
  git('tag', '--no-sign', tag);
  const sha = git('rev-parse', 'HEAD');
  const runs = ['desktop-mac.yml', 'desktop.yml'].map((name, i) => ({
    id: 11 + i, head_branch: tag, head_sha: sha, path: '.github/workflows/' + name,
    head_repository: { full_name: 'JosssphZhou/poki' }, event: 'push', status: 'completed', conclusion: 'success',
  }));
  const remote = join(cwd, 'remote.json');
  const state = { id: 0, writes: [], runs, releases: {}, artifacts: {
    11: { name: 'poki-setup-macos', files: { [mac]: 'dmg' } },
    12: { name: 'poki-setup-Windows-windows-2022', files: { [windows]: 'exe' } },
  } };
  for (const ref of rolling) {
    state.releases[ref] = { tagName: ref, isDraft: false, isPrerelease: true,
      assets: [...phone, ...old, sums].map(name => ({ name, digest: 'sha256:' + hash(name), state: 'uploaded',
        apiUrl: 'https://api.github.com/repos/JosssphZhou/poki/releases/assets/' + ++state.id })) };
  }
  writeFileSync(join(cwd, 'gh'), stub, { mode: 0o755 });
  let attempt = 0;
  function run({ source = '', input = tag, dry = false } = {}) {
    const output = join(cwd, 'output-' + ++attempt);
    const resultFile = join(cwd, 'result-' + attempt);
    writeFileSync(remote, JSON.stringify(state));
    const result = spawnSync(process.execPath, [script, '--tag', input, '--output', output, ...(dry ? ['--dry-run'] : [])], {
      cwd, encoding: 'utf8', env: { PATH: cwd + delimiter + process.env.PATH, SOURCE_SHA: source, GITHUB_OUTPUT: resultFile },
    });
    Object.assign(state, read(remote));
    return { ...result, output, result: existsSync(resultFile) ? readFileSync(resultFile, 'utf8') : '' };
  }
  return { cwd, sha, state, run };
}

function assertPrepared(cwd, output, release) {
  assert.deepEqual(readdirSync(output).sort(), [mac, windows, sums]);
  assert.equal(readFileSync(join(output, sums), 'utf8'), hash('dmg') + '  ' + mac + '\n' + hash('exe') + '  ' + windows + '\n');
  const keys = generateKeyPairSync('ed25519');
  writeFileSync(join(cwd, 'config.json'), JSON.stringify({ url: 'https://example.com/catalog.json',
    public_key: keys.publicKey.export({ type: 'spki', format: 'der' }).subarray(-32).toString('hex') }));
  writeFileSync(join(cwd, 'release.json'), JSON.stringify({
    tag_name: release.tagName, draft: release.isDraft, prerelease: release.isPrerelease, published_at: '2026-01-01T00:00:00Z',
    html_url: 'https://github.com/JosssphZhou/poki/releases/tag/' + tag,
    assets: release.assets.map(a => ({ ...a, browser_download_url: 'https://github.com/JosssphZhou/poki/releases/download/' + tag + '/' + a.name })),
  }));
  const prepared = spawnSync(process.execPath, [mirror, '--release', 'release.json', '--assets', output,
    '--config', 'config.json', '--output', 'catalog'], { cwd, encoding: 'utf8',
    env: { POKI_RELEASE_SIGNING_KEY: keys.privateKey.export({ type: 'pkcs8', format: 'pem' }) } });
  assert.equal(prepared.status, 0, prepared.stderr);
  assert.match(prepared.stdout, /Prepared only/);
}

test('publishes a verified draft, preserves phone assets on all channels and replays without writes', t => {
  const { cwd, sha, state, run } = fixture(t);
  const before = structuredClone(state.releases);
  const first = run({ source: sha });
  assert.equal(first.status, 0, first.stderr);
  assert.equal(first.result, 'tag=' + tag + '\n');
  const release = state.releases[tag];
  assertPrepared(cwd, first.output, release);
  const writes = state.writes.filter(w => w[1] === tag);
  assert.deepEqual(writes.map(w => w[0]), ['create', 'upload', 'edit']);
  assert.ok(writes[0].includes('--draft') && writes[0].includes('--verify-tag'));
  for (const w of [writes[0], writes[2]]) assert.ok(w.includes('--prerelease') && w.includes('--latest=false'));
  for (const ref of rolling) {
    const assets = state.releases[ref].assets;
    assert.deepEqual(assets.filter(a => phone.includes(a.name)), before[ref].assets.filter(a => phone.includes(a.name)));
    assert.deepEqual(assets.map(a => a.name).sort(), [...phone, mac, windows, sums].sort());
    for (const a of release.assets) assert.equal(assets.find(b => b.name === a.name).digest, a.digest);
    const changes = state.writes.filter(w => w[1] === ref);
    assert.equal(changes[0][0], 'upload');
    assert.ok(changes.slice(1).every(w => w[0] === 'delete-asset'));
  }
  t.diagnostic('Verified gh writes: ' + state.writes.map(([op, ref]) => op === 'rename' ? op : op + ' ' + ref).join(' -> '));
  const count = state.writes.length;
  const duplicate = run({ source: sha });
  assert.equal(duplicate.status, 0, duplicate.stderr);
  assert.equal(duplicate.result, '');
  const manual = run();
  assert.equal(manual.status, 0, manual.stderr);
  assert.equal(manual.result, first.result);
  assert.equal(state.writes.length, count);

  state.artifacts[11].files[mac] = 'different build with the same name';
  const conflict = run();
  assert.equal(conflict.status, 1);
  assert.match(conflict.stderr, /mismatched GitHub asset/);
  assert.equal(conflict.result, '');
  assert.equal(state.writes.length, count);
});

test('dry-run normalizes the original DMG and Tauri names using the tagged commit count', t => {
  const { state, run } = fixture(t);
  state.artifacts[11].files = { 'PokiSetup-0.2.12-macos.dmg': 'dmg' };
  state.artifacts[12].files = { 'Poki Setup_0.2.12_x64-setup.exe': 'exe' };
  const result = run({ dry: true });
  assert.equal(result.status, 0, result.stderr);
  assert.deepEqual(readdirSync(result.output).sort(), [mac, windows, sums]);
  assert.equal(result.result, '');
  assert.deepEqual(state.writes, []);
});

test('rejects invalid tags, mismatched builds, incomplete artifacts and untrusted runs before writing', t => {
  const { state, run } = fixture(t);
  function reject(options, pattern) {
    const r = run(options);
    assert.equal(r.status, 1);
    assert.match(r.stderr, pattern);
    assert.equal(r.result, '');
    assert.deepEqual(state.writes, []);
  }
  reject({ input: 'desktop-v0.2.12-rc1' }, /Required/);
  reject({ source: 'a'.repeat(40) }, /head differs/);
  for (const files of [{}, { [windows.replace('0.2.12', '0.2.11')]: 'exe' },
    { [windows.replace('-1-', '-2-')]: 'exe' }, { [windows]: 'exe', 'other.exe': 'exe' }]) {
    state.artifacts[12].files = files;
    reject({}, /Expected one .*windows/);
  }
  state.artifacts[12].files = { [windows]: 'exe' };
  for (const change of [{ head_sha: 'b'.repeat(40) }, { head_branch: 'main' }, { conclusion: 'failure' },
    { head_repository: { full_name: 'fork/poki' } }]) {
    const original = structuredClone(state.runs[1]);
    Object.assign(state.runs[1], change);
    reject({}, /No successful desktop.yml/);
    state.runs[1] = original;
  }
  state.denied = rolling[2];
  reject({}, /403/);
  delete state.denied;
  state.releases[tag] = { tagName: tag, isDraft: false, isPrerelease: false, assets: [] };
  reject({}, /unexpected release type/);
  delete state.releases[tag];
  state.releases[rolling[0]].assets[0].name = 'PokiSetup-0.2.13-2-macos.dmg';
  reject({}, /downgrade/);
});

test('waits for the other build and skips absent channels on completion', t => {
  const { state, sha, run } = fixture(t);
  state.runs[0].status = 'in_progress';
  const early = run({ source: sha });
  assert.equal(early.status, 0, early.stderr);
  assert.equal(early.result, '');
  assert.deepEqual(state.writes, []);
  state.runs[0].status = 'completed';
  delete state.releases[rolling[2]];
  const ready = run({ source: sha });
  assert.equal(ready.status, 0, ready.stderr);
  assert.match(ready.stdout, /Skipping missing release app-alpha-latest/);
  assert.equal(ready.result, 'tag=' + tag + '\n');
  assert.equal(state.releases[rolling[2]], undefined);
});

test('GitHub digest mismatch leaves the release in draft and every rolling channel untouched', t => {
  const { state, run } = fixture(t);
  state.corrupt = tag;
  const before = structuredClone(state.releases);
  const result = run();
  assert.equal(result.status, 1);
  assert.match(result.stderr, /mismatched GitHub asset/);
  assert.equal(state.releases[tag].isDraft, true);
  for (const ref of rolling) assert.deepEqual(state.releases[ref], before[ref]);
  assert.equal(result.result, '');
});

for (const [scenario, fault, message] of [
  ['a later channel failure', 'failSwitch', /rename failed/],
  ['a partial upload', 'failUpload', /partial upload/],
  ['a failed asset readback', 'corrupt', /mismatched GitHub asset/],
]) {
  test(scenario + ' restores all four asset sets before a successful retry', t => {
    const { state, run } = fixture(t);
    if (fault === 'failUpload') {
      // A matching installer from an earlier run must survive this run's rollback.
      state.releases[rolling[0]].assets.push({
        name: mac, size: 3, digest: 'sha256:' + hash('dmg'), state: 'uploaded',
        apiUrl: 'https://api.github.com/repos/JosssphZhou/poki/releases/assets/' + ++state.id,
      });
    }
    const before = structuredClone(state.releases);
    state[fault] = rolling[1];
    const failed = run();
    assert.equal(failed.status, 1);
    assert.match(failed.stderr, message);
    assert.equal(failed.result, '');
    const after = Object.fromEntries(rolling.map(ref => [ref, state.releases[ref]]));
    t.diagnostic(rolling.map(ref => ref + ': ' + before[ref].assets.length + ' -> ' + after[ref].assets.length).join(', '));
    assert.deepEqual(after, before);

    delete state[fault];
    const retry = run();
    assert.equal(retry.status, 0, retry.stderr);
    for (const ref of rolling) {
      assert.deepEqual(state.releases[ref].assets.map(a => a.name).sort(), [...phone, mac, windows, sums].sort());
    }
    assert.equal(retry.result, 'tag=' + tag + '\n');
  });
}
