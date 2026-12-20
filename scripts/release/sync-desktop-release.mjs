#!/usr/bin/env node
import { execFileSync, spawnSync } from 'node:child_process';
import { createHash, randomUUID } from 'node:crypto';
import { appendFileSync, copyFileSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { parseArgs } from 'node:util';

const { values } = parseArgs({ options: {
  tag: { type: 'string' }, output: { type: 'string' }, 'dry-run': { type: 'boolean' },
} });
const { tag } = values;
const repo = 'JosssphZhou/poki';
const manifest = 'SHA256SUMS-desktop.txt';
const channels = ['app-prealpha-latest', 'ios-prealpha-latest', 'app-alpha-latest', 'ios-alpha-latest'];
const platforms = [
  { workflow: 'desktop-mac.yml', artifact: 'poki-setup-macos', suffix: 'macos.dmg' },
  { workflow: 'desktop.yml', artifact: 'poki-setup-Windows-windows-2022', suffix: 'windows-x64-setup.exe' },
];

function gh(...args) {
  const result = spawnSync('gh', args, {
    env: { ...process.env, GH_REPO: repo }, encoding: 'utf8', maxBuffer: 8 * 1024 * 1024,
  });
  if (result.error) throw result.error;
  if (result.status !== 0) {
    if (args[1] === 'view' && result.stderr.trim() === 'release not found') return null;
    throw new Error(`gh ${args[0]} ${args[1]} failed: ${result.stderr.trim()}`);
  }
  return result.stdout;
}

function findBuild(platform, sha) {
  const path = `repos/${repo}/actions/workflows/${platform.workflow}/runs?event=push&head_sha=${sha}&per_page=100`;
  const { workflow_runs: runs } = JSON.parse(gh('api', path));
  const run = runs.find(r => r.head_branch === tag && r.event === 'push' &&
    r.head_sha === sha && r.head_repository?.full_name === repo && r.path === `.github/workflows/${platform.workflow}`);
  if (run?.status === 'completed' && run.conclusion === 'success') return run.id;
  if (process.env.SOURCE_SHA && (!run || run.status !== 'completed')) return null;
  throw new Error(`No successful ${platform.workflow} build for ${tag} at ${sha}`);
}

function describe(file, name) {
  const bytes = readFileSync(file);
  if (!bytes.length) throw new Error(`Empty asset: ${name}`);
  return { file, name, size: bytes.length, digest: 'sha256:' + createHash('sha256').update(bytes).digest('hex') };
}

function prepare(version, build, ids, temp, output) {
  mkdirSync(output, { recursive: true });
  if (readdirSync(output).length) throw new Error('Use an empty output directory');
  const installers = platforms.map(({ workflow, artifact, suffix }, i) => {
    const dir = join(temp, workflow);
    gh('run', 'download', String(ids[i]), '--name', artifact, '--dir', dir);
    const files = readdirSync(dir, { withFileTypes: true });
    const name = `PokiSetup-${version}-${build}-${suffix}`;
    const allowed = [name, `PokiSetup-${version}-${suffix}`];
    if (suffix.endsWith('.exe')) allowed.push(`Poki Setup_${version}_x64-setup.exe`);
    if (files.length !== 1 || !files[0].isFile() || !allowed.includes(files[0].name)) {
      throw new Error(`Expected one ${name} or its unnumbered build artifact in ${artifact}`);
    }
    const file = join(output, name);
    copyFileSync(join(dir, files[0].name), file);
    return describe(file, name);
  });
  const sums = installers.map(a => `${a.digest.slice(7)}  ${a.name}\n`).join('');
  const file = join(output, manifest);
  writeFileSync(file, sums);
  process.stdout.write(sums);
  return [...installers, describe(file, manifest)];
}

function view(ref) {
  const json = gh('release', 'view', ref, '--json', 'tagName,isDraft,isPrerelease,assets');
  if (json === null) return null;
  const release = JSON.parse(json);
  if (release.tagName !== ref || (release.isDraft ? ref !== tag : !release.isPrerelease)) {
    throw new Error(`Refusing to change ${ref}: unexpected release type`);
  }
  return release;
}

function matches(asset, expected) {
  return asset?.state === 'uploaded' && asset.size === expected.size && asset.digest === expected.digest;
}

function verify(release, expected) {
  for (const file of expected) {
    if (!matches(release.assets.find(a => a.name === file.name), file)) {
      throw new Error(`${release.tagName}: missing or mismatched GitHub asset ${file.name}`);
    }
  }
  if (release.tagName === tag && release.assets.length !== 3) throw new Error(`Unexpected assets on ${tag}`);
}

function missingFiles(release, files) {
  return files.filter(file => {
    const existing = release.assets.find(a => a.name === file.name);
    if (existing && !matches(existing, file)) {
      throw new Error(`Conflicting asset on ${release.tagName}: ${file.name}`);
    }
    return !existing;
  });
}

function publishDesktop(version, files) {
  let release = view(tag);
  if (!release) {
    gh('release', 'create', tag, '--verify-tag', '--draft', '--prerelease', '--latest=false',
      '--title', `Poki Setup ${version}`, '--notes', 'Poki Setup for macOS and Windows.');
    release = view(tag);
  }
  if (release.isDraft) {
    if (release.assets.some(a => !files.some(file => file.name === a.name))) {
      throw new Error(`Unexpected assets on ${tag}`);
    }
    const missing = missingFiles(release, files);
    if (missing.length) gh('release', 'upload', tag, ...missing.map(a => a.file));
    verify(view(tag), files);
    gh('release', 'edit', tag, '--draft=false', '--prerelease', '--latest=false');
  }
  const published = release.isDraft ? view(tag) : release;
  if (published.isDraft) throw new Error(`${tag} is still a draft`);
  verify(published, files);
  return release.isDraft;
}

function assetPath(asset) {
  const id = /\/releases\/assets\/(\d+)$/.exec(asset.apiUrl)?.[1];
  if (!id) throw new Error('Missing GitHub asset ID');
  return `repos/${repo}/releases/assets/${id}`;
}

function rename(asset, name) {
  gh('api', assetPath(asset), '-X', 'PATCH', '-f', `name=${name}`);
}

function rollback(uploads, backups) {
  for (const upload of uploads) {
    // The CLI can fail after uploading only part of a batch. Until readback
    // succeeds, only the unique staging names identify this run's additions.
    let assets = upload.assets;
    if (!assets) {
      try { assets = view(upload.ref).assets.filter(a => upload.names.has(a.name)); }
      catch (error) {
        console.error(`Could not inspect ${upload.ref}: ${error.message}`);
        continue;
      }
    }
    for (const asset of assets) {
      try { gh('api', assetPath(asset), '-X', 'DELETE'); }
      catch (error) { console.error(`Could not remove ${asset.name}: ${error.message}`); }
    }
  }
  for (const old of backups) {
    try { rename(old, manifest); }
    catch (error) { console.error(`Could not restore ${old.apiUrl}: ${error.message}`); }
  }
}

function syncChannels(targets, files, temp) {
  const checksum = files[2];
  const backup = `${manifest}.previous-${checksum.digest.slice(7)}`;
  const run = randomUUID();
  const uploads = [];
  const backups = [];
  let synced;
  try {
    // Never expose a partially uploaded batch to the PokiSetup-* promotion glob.
    for (const release of targets) {
      const old = release.assets.find(a => a.name === manifest);
      const missing = missingFiles(release, files.slice(0, 2));
      if (!matches(old, checksum)) missing.push(checksum);
      if (!missing.length) continue;

      const staged = missing.map(asset => {
        const name = asset === checksum ? `${manifest}.next-${run}` : `${run}-${asset.name}`;
        const file = join(temp, name);
        copyFileSync(asset.file, file);
        return { ...asset, name, file };
      });
      const names = new Map(staged.map((asset, i) => [asset.name, missing[i].name]));
      const upload = { ref: release.tagName, names, old };
      uploads.push(upload);
      gh('release', 'upload', upload.ref, ...staged.map(a => a.file));
      const ready = view(upload.ref);
      verify(ready, staged);
      // GitHub may list the uploads in any order. Switch the checksum last.
      upload.assets = staged.map(file => ready.assets.find(a => a.name === file.name));
    }

    for (const { assets, names, old } of uploads) {
      for (const asset of assets) {
        const name = names.get(asset.name);
        if (name === manifest && old) {
          backups.push(old);
          rename(old, backup);
        }
        rename(asset, name);
      }
    }
    synced = targets.map(r => view(r.tagName));
    for (const release of synced) verify(release, files);
  } catch (error) {
    rollback(uploads, backups);
    throw error;
  }

  let changed = uploads.length > 0;
  for (const release of synced) {
    for (const { name } of release.assets) {
      if (name === backup || isOlderInstaller(name, files[0].name)) {
        gh('release', 'delete-asset', release.tagName, name, '--yes');
        changed = true;
      }
    }
    console.log(`Verified ${release.tagName}`);
  }
  return changed;
}

function isOlderInstaller(name, target) {
  const pattern = /^PokiSetup-(\d+)\.(\d+)\.(\d+)(?:-(\d+))?-(?:macos\.dmg|windows-x64-setup\.exe)$/;
  const parts = pattern.exec(name);
  if (!parts) return false;
  const next = pattern.exec(target);
  for (let i = 1; i <= 4; i++) {
    const current = BigInt(parts[i] ?? 0);
    const incoming = BigInt(next[i]);
    if (current > incoming) throw new Error(`Refusing to downgrade ${name}`);
    if (current < incoming) return true;
  }
  return false;
}

function main() {
  const version = /^desktop-v(\d+\.\d+\.\d+)$/.exec(tag)?.[1];
  if (!version || !values.output) throw new Error('Required: --tag desktop-vX.Y.Z --output <empty directory> [--dry-run]');
  const git = (...args) => execFileSync('git', args, { encoding: 'utf8' }).trim();
  if (git('rev-parse', '--is-shallow-repository') !== 'false') throw new Error('Full tag history required');
  const sha = git('rev-parse', '--verify', `refs/tags/${tag}^{commit}`);
  if (process.env.SOURCE_SHA && process.env.SOURCE_SHA !== sha) throw new Error('Workflow head differs from tag');
  const build = git('rev-list', '--count', sha);
  const ids = platforms.map(platform => findBuild(platform, sha));
  if (ids.includes(null)) return console.log(`Waiting for both tagged builds of ${tag}`);
  console.log(`${tag} at ${sha}, build ${build}, runs ${ids.join(', ')}`);
  const temp = mkdtempSync(join(tmpdir(), 'poki-setup-'));
  try {
    const files = prepare(version, build, ids, temp, resolve(values.output));
    if (values['dry-run']) return;
    const targets = channels.map(ref => {
      const release = view(ref);
      if (!release) console.log(`Skipping missing release ${ref}`);
      for (const asset of release?.assets ?? []) isOlderInstaller(asset.name, files[0].name);
      return release;
    }).filter(Boolean);
    const published = publishDesktop(version, files);
    const synced = syncChannels(targets, files, temp);
    // Manual replay can retry a failed mirror even when every release already matches.
    if (process.env.GITHUB_OUTPUT && (published || synced || !process.env.SOURCE_SHA)) {
      appendFileSync(process.env.GITHUB_OUTPUT, `tag=${tag}\n`);
    }
  } finally {
    rmSync(temp, { recursive: true, force: true });
  }
}

try { main(); } catch (error) {
  console.error(error.message);
  process.exitCode = 1;
}
