import test from 'node:test';
import assert from 'node:assert/strict';
import { createHash, generateKeyPairSync, sign, verify } from 'node:crypto';
import { mkdtemp, mkdir, readFile, writeFile, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { execFileSync, spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const script = fileURLToPath(new URL('../scripts/release/publish-r2.mjs', import.meta.url));
const mac = 'PokiSetup-0.2.8-1913-macos.dmg';
const windows = 'PokiSetup-0.2.8-1913-windows-x64-setup.exe';
const desktopSums = 'SHA256SUMS-desktop.txt';

function writeIpaFixture(path, version, build, overrides = {}) {
  execFileSync('python3', ['-c', [
    'import json, plistlib, sys, zipfile',
    'info = {',
    '    "CFBundleShortVersionString": sys.argv[2],',
    '    "CFBundleVersion": sys.argv[3],',
    '    "DTXcode": "2720",',
    '    "DTXcodeBuild": "27B52",',
    '    "DTSDKName": "iphoneos27.2",',
    '    "DTSDKBuild": "24B8118",',
    '    "DTPlatformName": "iphoneos",',
    '    "DTPlatformVersion": "27.2",',
    '    "DTPlatformBuild": "24B8118",',
    '    "MinimumOSVersion": "18.0",',
    '}',
    'info.update(json.loads(sys.argv[4]))',
    'with zipfile.ZipFile(sys.argv[1], "w") as z:',
    '    z.writestr("Payload/Poki.app/Info.plist", plistlib.dumps(info))',
  ].join('\n'), path, version, build, JSON.stringify(overrides)]);
}

async function fixture(t, tag = 'app-0.4.1-beta.1', ipaOverrides = {}) {
  const root = await mkdtemp(join(tmpdir(), 'poki-publish-'));
  t.after(() => rm(root, { recursive: true, force: true }));
  const keys = generateKeyPairSync('ed25519');
  const config = { url: 'https://releases.example.com/catalog.json', public_key: keys.publicKey.export({ type: 'spki', format: 'der' }).subarray(-32).toString('hex') };
  const release = { tag_name: tag, name: 'Poki Beta', html_url: `https://github.com/JosssphZhou/poki/releases/tag/${tag}`, published_at: '2026-01-01T00:00:00Z', draft: false, prerelease: true, assets: [] };
  await mkdir(join(root, 'assets'));
  await mkdir(join(root, 'output'));
  const files = tag.startsWith('desktop-') ? [mac, windows, desktopSums] : ['Poki-external-0.4.1-1300.ipa', 'Poki-signing.zip', 'SHA256SUMS', 'poki-relay-worker.js'];
  for (const name of files) {
    const filePath = join(root, 'assets', name);
    let body;
    if (name.endsWith('.ipa')) {
      writeIpaFixture(filePath, '0.4.1', '1300', ipaOverrides);
      body = await readFile(filePath);
    } else {
      body = Buffer.from(name === desktopSums
        ? release.assets.map(asset => `${asset.digest.slice(7)}  ${asset.name}\n`).join('')
        : `synthetic publication fixture: ${name}`);
      await writeFile(filePath, body);
    }
    release.assets.push({ name, size: body.length, state: 'uploaded', digest: `sha256:${createHash('sha256').update(body).digest('hex')}`, browser_download_url: `https://github.com/JosssphZhou/poki/releases/download/${tag}/${name}` });
  }
  await writeFile(join(root, 'source.json'), JSON.stringify(config));
  await writeFile(join(root, 'release.json'), JSON.stringify(release));
  return { root, keys, release,
    run(extra = [], key = keys.privateKey) {
      return spawnSync(process.execPath, [script, '--release', join(root, 'release.json'), '--assets', join(root, 'assets'), '--output', join(root, 'output'), '--config', join(root, 'source.json'), ...extra], {
        encoding: 'utf8', env: { ...process.env, POKI_RELEASE_SIGNING_KEY: key.export({ type: 'pkcs8', format: 'pem' }) },
      });
    },
  };
}

test('a standalone Setup prerelease adds only the installers and checksum list to the signed catalog', async t => {
  const phone = await fixture(t);
  const baseline = phone.run();
  assert.equal(baseline.status, 0, baseline.stderr);
  const previous = join(phone.root, 'output/catalog.json');
  const f = await fixture(t, 'desktop-v0.2.8');
  await writeFile(join(f.root, 'source.json'), await readFile(join(phone.root, 'source.json')));

  const result = f.run(['--previous', previous], phone.keys.privateKey);
  assert.equal(result.status, 0, result.stderr);
  const envelope = JSON.parse(await readFile(join(f.root, 'output/catalog.json'), 'utf8'));
  const payload = Buffer.from(envelope.payload, 'base64');
  assert.ok(verify(null, payload, phone.keys.publicKey, Buffer.from(envelope.signature, 'base64')));
  const { releases } = JSON.parse(payload);
  assert.equal(releases[0].tag_name, 'desktop-v0.2.8');
  assert.deepEqual(releases[0].assets.map(a => a.name), [mac, windows, desktopSums]);
  assert.deepEqual(releases[1], JSON.parse(await readFile(join(phone.root, 'output/release.json'), 'utf8')));
});

test('ineligible or incomplete Setup releases leave the catalog intact', async t => {
  const cases = {
    draft: /Only published/,
    stable: /Only published/,
    unpublished: /Only published/,
    'moving tag': /Only published/,
    'missing Windows installer': /Setup needs/,
    'different build': /Setup needs/,
    'wrong version': /Setup needs/,
    'extra asset': /Setup needs/,
    'incomplete checksum list': /must list.*installer/,
    'mismatched checksum': /does not match SHA256SUMS-desktop/,
  };
  for (const [failure, reason] of Object.entries(cases)) {
    await t.test(failure, async t => {
      const f = await fixture(t, 'desktop-v0.2.8');
      const target = join(f.root, 'output/catalog.json');
      await writeFile(target, 'existing catalog');
      if (failure === 'draft') f.release.draft = true;
      if (failure === 'stable') f.release.prerelease = false;
      if (failure === 'unpublished') f.release.published_at = null;
      if (failure === 'moving tag') {
        f.release.tag_name = 'desktop-latest';
        f.release.html_url = f.release.html_url.replace('desktop-v0.2.8', 'desktop-latest');
      }
      if (failure === 'missing Windows installer') f.release.assets = f.release.assets.filter(asset => asset.name !== windows);
      if (failure === 'different build' || failure === 'wrong version') {
        const asset = f.release.assets.find(asset => asset.name === windows);
        const name = failure === 'different build' ? windows.replace('1913', '1914') : windows.replace('0.2.8', '0.2.9');
        await writeFile(join(f.root, 'assets', name), await readFile(join(f.root, 'assets', windows)));
        asset.browser_download_url = asset.browser_download_url.replace(windows, name);
        asset.name = name;
      }
      if (failure === 'extra asset') {
        const name = 'Poki-signing.zip';
        const body = 'unexpected asset';
        await writeFile(join(f.root, 'assets', name), body);
        f.release.assets.push({ name, size: body.length, state: 'uploaded', digest: `sha256:${createHash('sha256').update(body).digest('hex')}`, browser_download_url: `https://github.com/JosssphZhou/poki/releases/download/desktop-v0.2.8/${name}` });
      }
      if (failure === 'incomplete checksum list' || failure === 'mismatched checksum') {
        const path = join(f.root, 'assets', desktopSums);
        const lines = (await readFile(path, 'utf8')).trimEnd().split('\n');
        const body = failure === 'incomplete checksum list' ? `${lines[0]}\n` : `${'0'.repeat(64)}  ${mac}\n${lines[1]}\n`;
        await writeFile(path, body);
        const asset = f.release.assets.find(asset => asset.name === desktopSums);
        asset.size = body.length;
        asset.digest = `sha256:${createHash('sha256').update(body).digest('hex')}`;
      }
      await writeFile(join(f.root, 'release.json'), JSON.stringify(f.release));
      const result = f.run();
      assert.equal(result.status, 1);
      assert.match(result.stderr, reason);
      assert.equal(await readFile(target, 'utf8'), 'existing catalog');
    });
  }
});

test('the release CLI produces a verifiable catalog and retains historical releases', async t => {
  const f = await fixture(t);
  const history = { tag_name: 'ios-beta-0.4.0-1260', draft: false, prerelease: true, assets: [] };
  const payload = Buffer.from(JSON.stringify({ schema: 1, releases: [history] }));
  const previous = JSON.stringify({ payload: payload.toString('base64'), signature: sign(null, payload, f.keys.privateKey).toString('base64') });
  const previousFile = join(f.root, 'previous.json');
  await writeFile(previousFile, previous);
  const result = f.run(['--previous', previousFile]);
  assert.equal(result.status, 0, result.stderr);
  assert.match(result.stdout, /nothing uploaded/);
  const envelope = JSON.parse(await readFile(join(f.root, 'output/catalog.json'), 'utf8'));
  const bytes = Buffer.from(envelope.payload, 'base64');
  assert.ok(verify(null, bytes, f.keys.publicKey, Buffer.from(envelope.signature, 'base64')));
  const catalog = JSON.parse(bytes);
  assert.deepEqual(catalog.releases.map(r => r.tag_name), ['app-0.4.1-beta.1', 'ios-beta-0.4.0-1260']);
  assert.equal(catalog.releases[0].assets[0].browser_download_url, 'https://releases.example.com/releases/app-0.4.1-beta.1/Poki-external-0.4.1-1300.ipa');
  assert.equal(catalog.releases[0].assets[0].sha256, f.release.assets[0].digest.slice(7));
  assert.equal(await readFile(join(f.root, 'output/previous-catalog.json'), 'utf8'), previous);
});

test('untrusted publication inputs cannot replace a prepared catalog', async t => {
  for (const failure of ['key', 'file', 'draft', 'preview', 'path', 'previous-signature']) {
    await t.test(failure, async t => {
      const f = await fixture(t);
      const target = join(f.root, 'output/catalog.json');
      await writeFile(target, 'existing catalog');
      let key = f.keys.privateKey;
      const extra = [];
      if (failure === 'key') key = generateKeyPairSync('ed25519').privateKey;
      if (failure === 'file') await writeFile(join(f.root, 'assets/Poki-signing.zip'), 'corrupt archive');
      if (failure === 'draft') f.release.draft = true;
      if (failure === 'preview') f.release.tag_name = 'app-0.4.1-alpha.1300';
      if (failure === 'path') f.release.assets[0].name = '../outside.ipa';
      if (failure === 'previous-signature') {
        const file = join(f.root, 'previous.json');
        await writeFile(file, JSON.stringify({ payload: Buffer.from('{"schema":1,"releases":[]}').toString('base64'), signature: Buffer.alloc(64).toString('base64') }));
        extra.push('--previous', file);
      }
      await writeFile(join(f.root, 'release.json'), JSON.stringify(f.release));
      const result = f.run(extra, key);
      assert.equal(result.status, 1);
      const reasons = { key: /does not match/, file: /does not match/, draft: /Only published/, preview: /Only published/, path: /Invalid or duplicate/, 'previous-signature': /signature is invalid/ };
      assert.match(result.stderr, reasons[failure]);
      assert.equal(await readFile(target, 'utf8'), 'existing catalog');
    });
  }
});

test('a published release cannot be replaced with different bytes under the same tag', async t => {
  const f = await fixture(t);
  assert.equal(f.run().status, 0);
  const original = await readFile(join(f.root, 'output/catalog.json'), 'utf8');
  const previousFile = join(f.root, 'previous.json');
  await writeFile(previousFile, original);
  const changed = Buffer.from('a different but GitHub-matching signing archive');
  const asset = f.release.assets.find(a => a.name === 'Poki-signing.zip');
  asset.size = changed.length;
  asset.digest = `sha256:${createHash('sha256').update(changed).digest('hex')}`;
  await writeFile(join(f.root, 'assets', asset.name), changed);
  await writeFile(join(f.root, 'release.json'), JSON.stringify(f.release));
  const result = f.run(['--previous', previousFile]);
  assert.equal(result.status, 1);
  assert.match(result.stderr, /immutable/);
  assert.equal(await readFile(join(f.root, 'output/catalog.json'), 'utf8'), original);
});

test('isolated verification refuses release inputs and cannot delete the production catalog', async t => {
  const f = await fixture(t);
  const mixed = f.run(['--verify-upload', '--publish']);
  assert.equal(mixed.status, 1);
  assert.match(mixed.stderr, /Verification cannot be combined/);
  await writeFile(join(f.root, 'output/verification-object.json'), JSON.stringify({ object: 'catalog.json' }));
  const cleanup = spawnSync(process.execPath, [script, '--cleanup-verification', '--output', join(f.root, 'output')], { encoding: 'utf8' });
  assert.equal(cleanup.status, 1);
  assert.match(cleanup.stderr, /Cleanup is restricted/);
});

test('a Beta IPA built with a beta Xcode/SDK cannot enter the signed R2 catalog', async t => {
  const f = await fixture(t, 'app-0.4.1-beta.1', {
    DTXcode: '2730',
    DTXcodeBuild: '27C5020n',
    DTSDKName: 'iphoneos27.3',
    DTSDKBuild: '24C5037e',
    DTPlatformVersion: '27.3',
    DTPlatformBuild: '24C5037e',
  });
  const target = join(f.root, 'output/catalog.json');
  await writeFile(target, 'existing catalog');
  const result = f.run();
  assert.equal(result.status, 1);
  assert.match(result.stderr, /27C5020n|24C5037e/);
  assert.equal(await readFile(target, 'utf8'), 'existing catalog');
});
