#!/usr/bin/env node
import { spawnSync } from 'node:child_process';
import { cpSync, existsSync, mkdtempSync, readFileSync, rmSync, symlinkSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { parseArgs } from 'node:util';

const root = resolve(import.meta.dirname, '../..');
const usage = `Usage: npm run release:preflight -- --version X.Y.Z[-beta.N] [--channel beta|stable] [--setup-version X.Y.Z] [--offline] [--verify-host-xcode] [--json]
Requires Python 3.11+, Cargo and authenticated gh. Use npm run --silent for JSON.
Offline skips the thanks wall and requires cached crates and native/launcher/fetch-idevice.sh to have run.
Use --verify-host-xcode to also check the installed Xcode and SDK.`;
const setupPattern = /^\d+\.\d+\.\d+$/;

function options() {
  const { values } = parseArgs({ options: {
    version: { type: 'string' }, channel: { type: 'string' }, 'setup-version': { type: 'string' },
    offline: { type: 'boolean' }, 'verify-host-xcode': { type: 'boolean' },
    json: { type: 'boolean' }, help: { type: 'boolean', short: 'h' },
  } });
  if (values.help) return values;
  if (!/^\d+\.\d+\.\d+(-beta\.\d+)?$/.test(values.version)) throw new Error('Expected --version X.Y.Z or X.Y.Z-beta.N');
  const channel = values.version.includes('-beta.') ? 'beta' : 'stable';
  if (values.channel !== undefined && values.channel !== channel) throw new Error(`Expected --channel ${channel} for ${values.version}`);
  if (values['setup-version'] !== undefined && !setupPattern.test(values['setup-version'])) throw new Error('Expected --setup-version X.Y.Z');
  return { ...values, channel };
}

function run(command, args, cwd = root, stdout = 'pipe') {
  const env = { ...process.env, GIT_TERMINAL_PROMPT: '0', GH_PROMPT_DISABLED: '1' };
  // A caller in a Git hook may have exported the checkout's index and work tree.
  if (cwd !== root) {
    for (const key of ['GIT_DIR', 'GIT_WORK_TREE', 'GIT_INDEX_FILE', 'GIT_COMMON_DIR', 'GIT_OBJECT_DIRECTORY']) delete env[key];
  }
  const result = spawnSync(command, args, {
    cwd, encoding: 'utf8', stdio: ['ignore', stdout, 'pipe'], timeout: 180_000,
    env,
  });
  if (result.error) throw result.error;
  if (result.status !== 0) throw new Error(result.stderr.trim() || result.stdout?.trim() || `${command} exited with ${result.signal ?? result.status}`);
  return result.stdout?.trim();
}

// Keep independent failures within the same category, including both Cargo checks.
function check(name, inspect) {
  const failures = [];
  function attempt(label, fix, action) {
    try {
      return action();
    } catch (error) {
      failures.push({ label, error: error.message, fix });
    }
  }
  const detail = inspect(attempt);
  return { name, status: failures.length ? 'FAIL' : 'PASS', detail: failures.length ? undefined : detail, failures };
}

function read(file) {
  return readFileSync(join(root, file), 'utf8');
}

function toml(file) {
  return JSON.parse(run('python3', ['-B', '-c',
    'import json, sys, tomllib; print(json.dumps(tomllib.load(open(sys.argv[1], "rb"))))', file]));
}

function setupVersions(attempt, expected) {
  const workspace = 'desktop/Cargo.toml';
  const version = attempt(workspace, `$EDITOR ${workspace}`, () => {
    const value = toml(workspace).workspace?.package?.version;
    if (typeof value !== 'string' || !setupPattern.test(value)) throw new Error('Expected [workspace.package].version = "X.Y.Z"');
    return value;
  });
  let target = expected ?? version;
  function compare(value) {
    // If Cargo.toml was unreadable, still compare the remaining declarations.
    if (!target && typeof value === 'string' && setupPattern.test(value)) target = value;
    if (typeof value !== 'string' || value !== target) throw new Error(`Expected ${target ?? 'X.Y.Z'}, found ${value ?? 'no version'}`);
  }
  if (expected && version) attempt(workspace, `$EDITOR ${workspace}`, () => compare(version));
  for (const file of ['desktop/app/package.json', 'desktop/app/src-tauri/tauri.conf.json', 'desktop/app/package-lock.json']) {
    const fix = file.endsWith('package-lock.json') ? 'npm install --package-lock-only --ignore-scripts --prefix desktop/app' : `$EDITOR ${file}`;
    const data = attempt(file, fix, () => JSON.parse(read(file)));
    if (data === undefined) continue;
    attempt(file, fix, () => compare(data?.version));
    if (file.endsWith('package-lock.json')) {
      attempt(`${file} packages[""]`, fix, () => compare(data?.packages?.['']?.version));
    }
  }
  const lock = 'desktop/Cargo.lock';
  const fix = 'cargo metadata --format-version 1 --manifest-path desktop/Cargo.toml';
  const packages = attempt(lock, fix, () => {
    const entries = toml(lock).package;
    if (!Array.isArray(entries)) throw new Error('Missing [[package]] entries');
    return entries;
  });
  if (packages) {
    for (const member of ['core', 'cli', 'bridge', 'app']) {
      const name = `poki-setup-${member}`;
      attempt(`${lock} (${name})`, fix, () => compare(packages.find(pkg => pkg.name === name && !pkg.source)?.version));
    }
  }
  return `Poki Setup ${target} across manifests and locks`;
}

function metadata(manifest, offline, cwd = root) {
  const args = ['metadata', '--locked', '--format-version', '1', '--manifest-path', manifest];
  if (offline) args.push('--offline');
  run('cargo', args, cwd, 'ignore');
}

function launcherMetadata(offline) {
  const manifest = 'native/launcher/Cargo.toml';
  if (existsSync(join(root, '.deps/idevice-launcher/idevice/Cargo.toml'))) {
    return metadata(manifest, offline);
  }
  if (offline) throw new Error('Missing .deps/idevice-launcher. Prepare the pinned dependency before running offline.');

  // The fetch helper derives its destination from its own path. Stage only its inputs
  // and the launcher outside the checkout, preserving Cargo's relative path to Setup.
  const dir = mkdtempSync(join(tmpdir(), 'poki-preflight-'));
  try {
    for (const file of ['bin/setup', 'native/patches', manifest, 'native/launcher/Cargo.lock',
      'native/launcher/fetch-idevice.sh', 'native/launcher/src', 'native/launcher/tests']) {
      cpSync(join(root, file), join(dir, file), { recursive: true });
    }
    symlinkSync(join(root, 'desktop'), join(dir, 'desktop'), 'dir');
    run('bash', ['native/launcher/fetch-idevice.sh'], dir);
    metadata(manifest, offline, dir);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

function toolchain(attempt, verifyHost) {
  const manifest = 'config/release-toolchain.json';
  const script = 'scripts/release/release-toolchain.py';
  const version = attempt(manifest, `$EDITOR ${manifest}`, () => run('python3', ['-B', '-c', `
import runpy, sys
from pathlib import Path
try:
    data = runpy.run_path(sys.argv[1])["load_manifest"](Path(sys.argv[2]))
    print(data["selected_xcode"]["version"])
except Exception as error:
    sys.exit(str(error))
`, script, manifest]));
  if (!version) return;
  // The separate Duo compatibility suite intentionally targets older SDKs.
  for (const file of ['.github/actions/build-ipa/action.yml', '.github/workflows/ios-ipa.yml',
    '.github/workflows/prealpha.yml', '.github/workflows/ios-app.yml', '.github/workflows/ios-gym.yml']) {
    attempt(file, `$EDITOR ${file}`, () => {
      const conflicts = [];
      for (const [index, line] of read(file).split('\n').entries()) {
        for (const match of line.split(/(?:^|\s)#/)[0].matchAll(/\bXcode[_-](\d[^/\s'"]*?)\.app\b/g)) {
          if (match[1] !== version) conflicts.push(`line ${index + 1}: ${match[0]}`);
        }
      }
      if (conflicts.length) throw new Error(`Expected Xcode ${version}, found ${conflicts.join(', ')}`);
    });
  }
  if (verifyHost) {
    const command = `python3 ${script} select-xcode --manifest ${manifest}`;
    return attempt('Host Xcode', `Install Xcode ${version} and rerun ${command}`, () =>
      run('python3', ['-B', script, 'select-xcode', '--manifest', manifest]));
  }
  return `Xcode ${version} matches the iOS build and Gym workflows`;
}

function preflight(args) {
  const { version, channel, offline } = args;
  const checks = [
    check('Changelog', attempt => attempt('CHANGELOG.md', '$EDITOR CHANGELOG.md', () =>
      run('python3', ['-B', '.github/scripts/promotion.py', 'changelog', '--version', version, '--channel', channel, '--file', 'CHANGELOG.md']))),
    offline ? { name: 'Thanks wall', status: 'SKIPPED', detail: 'offline', failures: [] } :
      check('Thanks wall', attempt => attempt('CONTRIBUTING.md', 'gh auth status && node bin/thanks-wall.mjs', () => {
        run(process.execPath, ['./bin/thanks-wall.mjs', '--check']);
        return 'CONTRIBUTING.md is up to date';
      })),
    check('Setup versions', attempt => setupVersions(attempt, args['setup-version'])),
    check('Cargo locks', attempt => {
      attempt('desktop/Cargo.lock', 'cargo metadata --format-version 1 --manifest-path desktop/Cargo.toml',
        () => metadata('desktop/Cargo.toml', offline));
      attempt('native/launcher/Cargo.lock', 'native/launcher/fetch-idevice.sh && cargo metadata --format-version 1 --manifest-path native/launcher/Cargo.toml',
        () => launcherMetadata(offline));
      return 'desktop and native/launcher passed cargo metadata --locked';
    }),
    check('Release toolchain', attempt => toolchain(attempt, args['verify-host-xcode'])),
  ];
  const ok = checks.every(item => item.status !== 'FAIL');
  if (args.json) {
    console.log(JSON.stringify({ version, channel, ok, checks }, null, 2));
  } else {
    console.log(`Poki ${version} (${channel}) release preflight`);
    for (const item of checks) {
      const status = item.status === 'SKIPPED' ? 'SKIPPED (offline)' : item.status;
      console.log(`${status}  ${item.name}${item.status === 'PASS' ? ' — ' + item.detail : ''}`);
      for (const { label, error, fix } of item.failures) console.log(`  ${label}: ${error}\n  Fix: ${fix}`);
    }
  }
  process.exitCode = ok ? 0 : 1;
}

let args;
try {
  args = options();
} catch (error) {
  if (process.argv.includes('--json')) console.log(JSON.stringify({ error: error.message, usage }));
  else console.error(`${error.message}\n${usage}`);
  process.exitCode = 2;
}
if (args?.help) console.log(usage);
else if (args) preflight(args);
