import test from 'node:test';
import assert from 'node:assert/strict';
import { execFileSync, spawnSync } from 'node:child_process';
import { accessSync, chmodSync, constants, existsSync, mkdtempSync, mkdirSync, readFileSync, realpathSync, rmSync, symlinkSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { delimiter, dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const root = resolve(dirname(fileURLToPath(import.meta.url)), '..');
const script = join(root, 'scripts/release/release-toolchain.py');
const manifest = join(root, 'config/release-toolchain.json');

function hasExecutableOnPath(cmd) {
  return (process.env.PATH || '').split(delimiter).filter(Boolean).some(entry => {
    try {
      accessSync(join(entry, cmd), constants.X_OK);
      return true;
    } catch {
      return false;
    }
  });
}

const hasMacDitto = process.platform === 'darwin' && hasExecutableOnPath('ditto');

function writePlist(path, obj) {
  mkdirSync(dirname(path), { recursive: true });
  execFileSync('python3', [
    '-c',
    'import json, plistlib, sys; open(sys.argv[1], "wb").write(plistlib.dumps(json.loads(sys.argv[2])))',
    path,
    JSON.stringify(obj),
  ]);
}

function makeXcodeBundle(appsDir, bundleName, {
  version,
  build,
  dtXcode,
  sdkVersion,
  sdkBuild,
  platformBuild = sdkBuild,
  sdkName = `iphoneos${sdkVersion}`,
  omitSdkSystemVersion = false,
}) {
  const app = join(appsDir, bundleName);
  const dev = join(app, 'Contents/Developer');
  const platform = join(dev, 'Platforms/iPhoneOS.platform');
  const sdk = join(platform, `Developer/SDKs/iPhoneOS${sdkVersion}.sdk`);
  mkdirSync(sdk, { recursive: true });
  writePlist(join(app, 'Contents/Info.plist'), {
    CFBundleShortVersionString: version,
    DTXcode: dtXcode,
    DTXcodeBuild: 'bootstrap',
  });
  writePlist(join(app, 'Contents/version.plist'), {
    CFBundleShortVersionString: version,
    ProductBuildVersion: build,
    ProjectName: 'IDEApplication',
  });
  writePlist(join(platform, 'Info.plist'), {
    CFBundleShortVersionString: sdkVersion,
    AdditionalInfo: {
      DTPlatformName: 'iphoneos',
      DTPlatformVersion: sdkVersion,
    },
  });
  writePlist(join(platform, 'version.plist'), {
    CFBundleShortVersionString: sdkVersion,
    ProductBuildVersion: platformBuild,
    ProjectName: 'PlatformSupport',
  });
  writePlist(join(sdk, 'SDKSettings.plist'), {
    CanonicalName: sdkName,
    DisplayName: `iOS ${sdkVersion}`,
    Version: sdkVersion,
    IsBaseSDK: 'YES',
  });
  if (!omitSdkSystemVersion) {
    writePlist(join(sdk, 'System/Library/CoreServices/SystemVersion.plist'), {
      ProductName: 'iPhone OS',
      ProductVersion: sdkVersion,
      ProductBuildVersion: sdkBuild,
    });
  }
  symlinkSync(`iPhoneOS${sdkVersion}.sdk`, join(platform, 'Developer/SDKs/iPhoneOS.sdk'));
  return { app, dev, sdk };
}

function makeToolchainStubs(binDir, { defaultDeveloperDir, overrideLive = {} } = {}) {
  mkdirSync(binDir, { recursive: true });
  const stubLib = `
const fs = require('node:fs');
const path = require('node:path');
const { execFileSync } = require('node:child_process');
function readPlist(file) {
  const cleanEnv = { ...process.env };
  delete cleanEnv.DEVELOPER_DIR;
  return JSON.parse(execFileSync('python3', [
    '-c',
    'import json, plistlib, sys; print(json.dumps(plistlib.load(open(sys.argv[1], "rb"))))',
    file,
  ], { encoding: 'utf8', env: cleanEnv }));
}
function activeDev() {
  const dev = process.env.DEVELOPER_DIR || process.env.STUB_SELECTED_DEVELOPER_DIR || ${JSON.stringify(defaultDeveloperDir || '')};
  if (!dev) process.exit(1);
  return fs.realpathSync(dev);
}
module.exports = { fs, path, readPlist, activeDev };
`;
  writeFileSync(join(binDir, '_stub.cjs'), stubLib);

  const nodeBin = process.execPath;
  const xcodeSelect = `#!${nodeBin}
const { activeDev } = require('./_stub.cjs');
const args = process.argv.slice(2);
if (args[0] === '-p' || args[0] === '--print-path') {
  console.log(process.env.STUB_SELECTED_DEVELOPER_DIR || activeDev());
  process.exit(0);
}
process.exit(1);
`;
  writeFileSync(join(binDir, 'xcode-select'), xcodeSelect);
  chmodSync(join(binDir, 'xcode-select'), 0o755);

  const xcodebuild = `#!${nodeBin}
const { path, readPlist, activeDev } = require('./_stub.cjs');
const overrides = ${JSON.stringify(overrideLive)};
const dev = activeDev();
const app = path.resolve(dev, '..', '..');
const args = process.argv.slice(2);
if (args.length === 1 && args[0] === '-version') {
  const ver = readPlist(path.join(app, 'Contents/version.plist'));
  const xVer = overrides.xcodeVersion ?? ver.CFBundleShortVersionString;
  const xBuild = overrides.xcodeBuild ?? ver.ProductBuildVersion;
  console.log('Xcode ' + xVer);
  console.log('Build version ' + xBuild);
  process.exit(0);
}
process.exit(1);
`;
  writeFileSync(join(binDir, 'xcodebuild'), xcodebuild);
  chmodSync(join(binDir, 'xcodebuild'), 0o755);

  const xcrun = `#!${nodeBin}
const { fs, path, readPlist, activeDev } = require('./_stub.cjs');
const overrides = ${JSON.stringify(overrideLive)};
const dev = activeDev();
const args = process.argv.slice(2);
const sdkIdx = args.indexOf('--sdk');
const sdkArg = sdkIdx >= 0 ? args[sdkIdx + 1] : '';
if (sdkArg !== 'iphoneos') process.exit(1);
const sdkLink = path.join(dev, 'Platforms/iPhoneOS.platform/Developer/SDKs/iPhoneOS.sdk');
const sdkPath = fs.realpathSync(sdkLink);
const settings = readPlist(path.join(sdkPath, 'SDKSettings.plist'));
const sysVerPath = path.join(sdkPath, 'System/Library/CoreServices/SystemVersion.plist');
const sysVer = fs.existsSync(sysVerPath) ? readPlist(sysVerPath) : {};
if (args.includes('--show-sdk-version')) {
  console.log(overrides.sdkVersion ?? settings.Version);
  process.exit(0);
}
if (args.includes('--show-sdk-build-version')) {
  const b = overrides.sdkBuild ?? sysVer.ProductBuildVersion;
  if (!b) process.exit(1);
  console.log(b);
  process.exit(0);
}
if (args.includes('--show-sdk-path')) {
  console.log(overrides.sdkPath ?? sdkPath);
  process.exit(0);
}
process.exit(1);
`;
  writeFileSync(join(binDir, 'xcrun'), xcrun);
  chmodSync(join(binDir, 'xcrun'), 0o755);
}

test('select-xcode picks verified stable Xcode 27.2 and ignores symlinked 27.3 beta/RC bundles', t => {
  const dir = mkdtempSync(join(tmpdir(), 'poki-release-toolchain-select-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const apps = join(dir, 'Applications');
  const bin = join(dir, 'bin');
  mkdirSync(apps);

  const stable = makeXcodeBundle(apps, 'Xcode_27.2.app', {
    version: '27.2', build: '27B52', dtXcode: '2720', sdkVersion: '27.2', sdkBuild: '24B8118',
  });
  makeXcodeBundle(apps, 'Xcode_27.3_beta.app', {
    version: '27.3', build: '27C5020n', dtXcode: '2730', sdkVersion: '27.3', sdkBuild: '24C5037e',
  });
  symlinkSync('Xcode_27.3_beta.app', join(apps, 'Xcode_27.3.app'));
  makeXcodeBundle(apps, 'Xcode_27.3_Release_Candidate.app', {
    version: '27.3', build: '27C47', dtXcode: '2730', sdkVersion: '27.3', sdkBuild: '24C60',
  });
  makeToolchainStubs(bin, { defaultDeveloperDir: stable.dev });

  const res = spawnSync('python3', [script, 'select-xcode', '--applications-dir', apps, '--manifest', manifest, '--format', 'json'], {
    encoding: 'utf8',
    env: { PATH: `${bin}:/usr/bin:/bin` },
  });
  assert.equal(res.status, 0, res.stdout + res.stderr);
  const data = JSON.parse(res.stdout);
  assert.equal(data.status, 'ok');
  assert.equal(data.xcode_version, '27.2');
  assert.equal(data.xcode_build, '27B52');
  assert.equal(data.sdk_name, 'iphoneos27.2');
  assert.equal(data.sdk_build, '24B8118');
  assert.equal(data.developer_dir, realpathSync(stable.dev));
});

test('select-xcode and verify-env fail closed on spoofed directory names, beta/RC bundles, or live tool mismatch', async t => {
  await t.test('rejects a beta Xcode renamed to Xcode_27.2.app', t => {
    const dir = mkdtempSync(join(tmpdir(), 'poki-release-toolchain-spoof-'));
    t.after(() => rmSync(dir, { recursive: true, force: true }));
    const apps = join(dir, 'Applications');
    const bin = join(dir, 'bin');
    mkdirSync(apps);
    const spoofed = makeXcodeBundle(apps, 'Xcode_27.2.app', {
      version: '27.3', build: '27C5020n', dtXcode: '2730', sdkVersion: '27.3', sdkBuild: '24C5037e',
    });
    makeToolchainStubs(bin, { defaultDeveloperDir: spoofed.dev });

    const sel = spawnSync('python3', [script, 'select-xcode', '--applications-dir', apps, '--manifest', manifest], {
      encoding: 'utf8',
      env: { PATH: `${bin}:/usr/bin:/bin` },
    });
    assert.equal(sel.status, 1);
    assert.match(sel.stderr, /27C5020n/);
    assert.match(sel.stderr, /24C5037e/);

    const envRes = spawnSync('python3', [script, 'verify-env', '--developer-dir', spoofed.dev, '--manifest', manifest], {
      encoding: 'utf8',
      env: { PATH: `${bin}:/usr/bin:/bin` },
    });
    assert.equal(envRes.status, 1);
    assert.match(envRes.stderr, /27C5020n|prerelease|beta/i);
  });

  await t.test('rejects an RC symlink even when the symlink name has no beta/RC marker', t => {
    const dir = mkdtempSync(join(tmpdir(), 'poki-release-toolchain-rc-'));
    t.after(() => rmSync(dir, { recursive: true, force: true }));
    const apps = join(dir, 'Applications');
    const bin = join(dir, 'bin');
    mkdirSync(apps);
    makeXcodeBundle(apps, 'Xcode_27.2_Release_Candidate.app', {
      version: '27.2', build: '27B52', dtXcode: '2720', sdkVersion: '27.2', sdkBuild: '24B8118',
    });
    symlinkSync('Xcode_27.2_Release_Candidate.app', join(apps, 'Xcode_27.2.app'));
    const linkDev = join(apps, 'Xcode_27.2.app/Contents/Developer');
    makeToolchainStubs(bin, { defaultDeveloperDir: linkDev });

    const envRes = spawnSync('python3', [script, 'verify-env', '--developer-dir', linkDev, '--manifest', manifest], {
      encoding: 'utf8',
      env: { PATH: `${bin}:/usr/bin:/bin` },
    });
    assert.equal(envRes.status, 1);
    assert.match(envRes.stderr, /Release_Candidate|prerelease/i);
  });

  await t.test('rejects active env when live xcrun SDK build disagrees with on-disk plist', t => {
    const dir = mkdtempSync(join(tmpdir(), 'poki-release-toolchain-drift-'));
    t.after(() => rmSync(dir, { recursive: true, force: true }));
    const apps = join(dir, 'Applications');
    const bin = join(dir, 'bin');
    mkdirSync(apps);
    const stable = makeXcodeBundle(apps, 'Xcode_27.2.app', {
      version: '27.2', build: '27B52', dtXcode: '2720', sdkVersion: '27.2', sdkBuild: '24B8118',
    });
    makeToolchainStubs(bin, { defaultDeveloperDir: stable.dev, overrideLive: { sdkBuild: '24C5037e' } });

    const envRes = spawnSync('python3', [script, 'verify-env', '--developer-dir', stable.dev, '--manifest', manifest], {
      encoding: 'utf8',
      env: { PATH: `${bin}:/usr/bin:/bin` },
    });
    assert.equal(envRes.status, 1);
    assert.match(envRes.stderr, /24C5037e/);
  });

  await t.test('passes verify-env when active toolchain matches pinned stable Xcode 27.2 and official SDK 24B8118', t => {
    const dir = mkdtempSync(join(tmpdir(), 'poki-release-toolchain-ok-'));
    t.after(() => rmSync(dir, { recursive: true, force: true }));
    const apps = join(dir, 'Applications');
    const bin = join(dir, 'bin');
    mkdirSync(apps);
    const stable = makeXcodeBundle(apps, 'Xcode_27.2.app', {
      version: '27.2', build: '27B52', dtXcode: '2720', sdkVersion: '27.2', sdkBuild: '24B8118',
    });
    makeToolchainStubs(bin, { defaultDeveloperDir: stable.dev });

    const envRes = spawnSync('python3', [script, 'verify-env', '--manifest', manifest, '--format', 'markdown'], {
      encoding: 'utf8',
      env: { PATH: `${bin}:/usr/bin:/bin` },
    });
    assert.equal(envRes.status, 0, envRes.stdout + envRes.stderr);
    assert.match(envRes.stdout, /Xcode 27\.2 \(27B52\)/);
    assert.match(envRes.stdout, /`iphoneos27\.2` \(24B8118\)/);
  });
});

function stablePlist(version = '0.5.4', build = '3043', overrides = {}) {
  return {
    CFBundleShortVersionString: version,
    CFBundleVersion: build,
    DTXcode: '2720',
    DTXcodeBuild: '27B52',
    DTSDKName: 'iphoneos27.2',
    DTSDKBuild: '24B8118',
    DTPlatformName: 'iphoneos',
    DTPlatformVersion: '27.2',
    DTPlatformBuild: '24B8118',
    MinimumOSVersion: '18.0',
    ...overrides,
  };
}

function makeAppBundle(parentDir, { version = '0.5.4', build = '3043', appOverrides = {}, widgetOverrides = {} } = {}) {
  const app = join(parentDir, 'Poki.app');
  mkdirSync(join(app, 'PlugIns/PokiWidgets.appex'), { recursive: true });
  writePlist(join(app, 'Info.plist'), stablePlist(version, build, appOverrides));
  writePlist(join(app, 'PlugIns/PokiWidgets.appex/Info.plist'), stablePlist(version, build, widgetOverrides));
  return app;
}

function makeIpaBundle(ipaPath, { version = '0.5.4', build = '3043', appOverrides = {}, widgetOverrides = {}, omitWidget = false } = {}) {
  const entries = {
    'Payload/Poki.app/Info.plist': stablePlist(version, build, appOverrides),
  };
  if (!omitWidget) {
    entries['Payload/Poki.app/PlugIns/PokiWidgets.appex/Info.plist'] = stablePlist(version, build, widgetOverrides);
  }
  execFileSync('python3', [
    '-c',
    [
      'import json, plistlib, sys, zipfile',
      'entries = json.loads(sys.argv[2])',
      'with zipfile.ZipFile(sys.argv[1], "w") as z:',
      '    for name, data in entries.items():',
      '        z.writestr(name, plistlib.dumps(data))',
    ].join('\n'),
    ipaPath,
    JSON.stringify(entries),
  ]);
}

test('verify-ipa and verify-app enforce approved stable toolchain metadata across main app and extensions', async t => {
  const dir = mkdtempSync(join(tmpdir(), 'poki-release-toolchain-ipa-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));

  await t.test('accepts an IPA built with approved Xcode 27.2 (27B52) and iOS 27.2 SDK (24B8118)', () => {
    const ipa = join(dir, 'ok.ipa');
    makeIpaBundle(ipa);
    const res = spawnSync('python3', [
      script, 'verify-ipa', ipa, '--version', '0.5.4', '--build', '3043',
      '--expected-xcode-build', '27B52', '--expected-sdk-build', '24B8118',
      '--manifest', manifest, '--format', 'json',
    ], { encoding: 'utf8' });
    assert.equal(res.status, 0, res.stdout + res.stderr);
    const parsed = JSON.parse(res.stdout);
    assert.equal(parsed.status, 'ok');
    assert.equal(parsed.xcode_build, '27B52');
    assert.equal(parsed.sdk_build, '24B8118');
    assert.equal(parsed.minimum_os_version, '18.0');
    assert.equal(parsed.bundles.length, 2);
  });

  await t.test('rejects an IPA built with Xcode 27.3 beta SDK (27C5020n / 24C5037e)', () => {
    const ipa = join(dir, 'beta.ipa');
    const beta = { DTXcode: '2730', DTXcodeBuild: '27C5020n', DTSDKName: 'iphoneos27.3', DTSDKBuild: '24C5037e', DTPlatformVersion: '27.3', DTPlatformBuild: '24C5037e' };
    makeIpaBundle(ipa, { appOverrides: beta, widgetOverrides: beta });
    const res = spawnSync('python3', [script, 'verify-ipa', ipa, '--manifest', manifest], { encoding: 'utf8' });
    assert.equal(res.status, 1);
    assert.match(res.stderr, /27C5020n/);
    assert.match(res.stderr, /24C5037e/);
  });

  await t.test('rejects an IPA whose extension was built with a different or beta SDK', () => {
    const ipa = join(dir, 'mixed-ext.ipa');
    makeIpaBundle(ipa, {
      widgetOverrides: { DTSDKName: 'iphoneos27.3', DTSDKBuild: '24C5037e', DTPlatformBuild: '24C5037e', DTPlatformVersion: '27.3' },
    });
    const res = spawnSync('python3', [script, 'verify-ipa', ipa, '--manifest', manifest], { encoding: 'utf8' });
    assert.equal(res.status, 1);
    assert.match(res.stderr, /PokiWidgets\.appex/);
  });

  await t.test('rejects an IPA missing DTXcodeBuild or DTSDKBuild instead of assuming stable', () => {
    const ipa = join(dir, 'missing-dt.ipa');
    makeIpaBundle(ipa, {
      appOverrides: { DTXcodeBuild: '', DTSDKBuild: '' },
    });
    const res = spawnSync('python3', [script, 'verify-ipa', ipa, '--manifest', manifest], { encoding: 'utf8' });
    assert.equal(res.status, 1);
    assert.match(res.stderr, /DTXcodeBuild|DTSDKBuild|missing/i);
  });

  await t.test('rejects an IPA whose MinimumOSVersion drifted away from 18.0', () => {
    const ipa = join(dir, 'bumped-min-os.ipa');
    makeIpaBundle(ipa, { appOverrides: { MinimumOSVersion: '27.3' } });
    const res = spawnSync('python3', [script, 'verify-ipa', ipa, '--manifest', manifest], { encoding: 'utf8' });
    assert.equal(res.status, 1);
    assert.match(res.stderr, /MinimumOSVersion.*27\.3.*18\.0/i);
  });

  await t.test('verify-app rejects beta-SDK .app bundles and accepts approved stable .app bundles on any platform', () => {
    const betaOverrides = { DTXcode: '2730', DTXcodeBuild: '27C5020n', DTSDKName: 'iphoneos27.3', DTSDKBuild: '24C5037e', DTPlatformVersion: '27.3', DTPlatformBuild: '24C5037e' };
    const betaApp = makeAppBundle(join(dir, 'verify-app-beta'), { appOverrides: betaOverrides, widgetOverrides: betaOverrides });
    const rejected = spawnSync('python3', [script, 'verify-app', betaApp, '--version', '0.5.4', '--build', '3043', '--manifest', manifest], { encoding: 'utf8' });
    assert.equal(rejected.status, 1);
    assert.match(rejected.stderr, /27C5020n|24C5037e/);

    const stableApp = makeAppBundle(join(dir, 'verify-app-stable'));
    const accepted = spawnSync('python3', [
      script, 'verify-app', stableApp, '--version', '0.5.4', '--build', '3043',
      '--expected-xcode-build', '27B52', '--expected-sdk-build', '24B8118',
      '--manifest', manifest, '--format', 'json',
    ], { encoding: 'utf8' });
    assert.equal(accepted.status, 0, accepted.stdout + accepted.stderr);
    const parsed = JSON.parse(accepted.stdout);
    assert.equal(parsed.status, 'ok');
    assert.equal(parsed.xcode_build, '27B52');
    assert.equal(parsed.sdk_build, '24B8118');
    assert.equal(parsed.bundles.length, 2);
  });

  await t.test(
    'package-app.sh blocks beta-SDK apps when --verify-release-toolchain is enabled, while leaving ordinary local packaging unblocked',
    { skip: hasMacDitto ? false : 'package-app.sh requires macOS ditto' },
    () => {
      const betaDir = join(dir, 'beta-app');
      const betaOverrides = { DTXcode: '2730', DTXcodeBuild: '27C5020n', DTSDKName: 'iphoneos27.3', DTSDKBuild: '24C5037e', DTPlatformVersion: '27.3', DTPlatformBuild: '24C5037e' };
      const betaApp = makeAppBundle(betaDir, { appOverrides: betaOverrides, widgetOverrides: betaOverrides });
      const localOut = join(dir, 'local-dev.ipa');
      const relOut = join(dir, 'release-blocked.ipa');
      const pkgScript = join(root, 'native/ios-app/scripts/package-app.sh');

      const localRun = spawnSync('bash', [pkgScript, betaApp, 'external', localOut, '0.5.4', '3043'], { encoding: 'utf8' });
      assert.equal(localRun.status, 0, localRun.stdout + localRun.stderr);

      const releaseRun = spawnSync('bash', [pkgScript, '--verify-release-toolchain', betaApp, 'external', relOut, '0.5.4', '3043'], { encoding: 'utf8' });
      assert.equal(releaseRun.status, 1);
      assert.match(releaseRun.stderr, /27C5020n|24C5037e/);

      const stableDir = join(dir, 'stable-app');
      const stableApp = makeAppBundle(stableDir);
      const stableOut = join(dir, 'release-ok.ipa');
      const stableRun = spawnSync('bash', [pkgScript, '--verify-release-toolchain', stableApp, 'external', stableOut, '0.5.4', '3043'], { encoding: 'utf8' });
      assert.equal(stableRun.status, 0, stableRun.stdout + stableRun.stderr);
    },
  );

  await t.test('verify-release checks every IPA on a GitHub release via read-only gh download', () => {
    const bin = join(dir, 'gh-bin');
    const assetsDir = join(dir, 'gh-assets');
    mkdirSync(bin, { recursive: true });
    mkdirSync(assetsDir, { recursive: true });
    makeIpaBundle(join(assetsDir, 'Poki-external-0.5.4-3043.ipa'));
    const gh = `#!${process.execPath}
const fs = require('node:fs');
const path = require('node:path');
const args = process.argv.slice(2);
if (args[0] === 'release' && args[1] === 'download') {
  const dir = args[args.indexOf('--dir') + 1];
  fs.mkdirSync(dir, { recursive: true });
  for (const name of fs.readdirSync(process.env.FIXTURE_ASSETS)) {
    fs.copyFileSync(path.join(process.env.FIXTURE_ASSETS, name), path.join(dir, name));
  }
  process.exit(0);
}
process.exit(1);
`;
    writeFileSync(join(bin, 'gh'), gh);
    chmodSync(join(bin, 'gh'), 0o755);

    const okRes = spawnSync('python3', [script, 'verify-release', 'app-0.5.4-beta.1', '--repo', 'example/poki', '--manifest', manifest, '--format', 'json'], {
      encoding: 'utf8',
      env: { PATH: `${bin}:/usr/bin:/bin`, FIXTURE_ASSETS: assetsDir },
    });
    assert.equal(okRes.status, 0, okRes.stdout + okRes.stderr);
    const parsed = JSON.parse(okRes.stdout);
    assert.equal(parsed.status, 'ok');
    assert.equal(parsed.tag, 'app-0.5.4-beta.1');
    assert.equal(parsed.ipas.length, 1);

    const beta = { DTXcode: '2730', DTXcodeBuild: '27C5020n', DTSDKName: 'iphoneos27.3', DTSDKBuild: '24C5037e', DTPlatformVersion: '27.3', DTPlatformBuild: '24C5037e' };
    makeIpaBundle(join(assetsDir, 'Poki-external-0.5.4-3043.ipa'), { appOverrides: beta, widgetOverrides: beta });
    const badRes = spawnSync('python3', [script, 'verify-release', 'app-0.5.4-beta.1', '--repo', 'example/poki', '--manifest', manifest], {
      encoding: 'utf8',
      env: { PATH: `${bin}:/usr/bin:/bin`, FIXTURE_ASSETS: assetsDir },
    });
    assert.equal(badRes.status, 1);
    assert.match(badRes.stderr, /27C5020n/);
  });
});

function readRepoFile(relPath) {
  return readFileSync(join(root, relPath), 'utf8');
}

function stepCommands(step) {
  const match = step.match(/^ {8}run: (.+)$/m);
  assert.ok(match, 'workflow step has a shell command');
  return match[1] === '|' ? step.slice(match.index + match[0].length).trimEnd() : match[1];
}

function makeBetaAndStableIpas(dir, version = '0.5.4', build = '3043') {
  const stableIpa = join(dir, 'stable.ipa');
  const betaIpa = join(dir, 'beta.ipa');
  makeIpaBundle(stableIpa, { version, build });
  const betaOverrides = {
    DTXcode: '2730',
    DTXcodeBuild: '27C5020n',
    DTSDKName: 'iphoneos27.3',
    DTSDKBuild: '24C5037e',
    DTPlatformVersion: '27.3',
    DTPlatformBuild: '24C5037e',
  };
  makeIpaBundle(betaIpa, { version, build, appOverrides: betaOverrides, widgetOverrides: betaOverrides });
  return { stableIpa, betaIpa };
}

test('external release workflows and scripts block beta/unverified toolchains at every entry and reuse boundary', async t => {
  const dir = mkdtempSync(join(tmpdir(), 'poki-release-entries-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const { stableIpa, betaIpa } = makeBetaAndStableIpas(dir);

  await t.test('build-ipa executes release-toolchain.py and fails closed before calling sudo xcode-select when pinned Xcode is absent', () => {
    const action = readRepoFile('.github/actions/build-ipa/action.yml');
    assert.doesNotMatch(action, /ls -d \/Applications\/Xcode_\*\.app/, 'build-ipa must not pick Xcode by directory glob');
    assert.match(action, /package-app\.sh[\s\S]*--verify-release-toolchain/);
    assert.match(action, /scripts\/release\/release-toolchain\.py verify-ipa/);

    const toolchainStep = action.split('\n    - id: toolchain\n')[1].split('\n    # The phone')[0];
    const runMatch = toolchainStep.match(/\n {6}run: \|\n([\s\S]+)$/);
    assert.ok(runMatch, 'build-ipa toolchain step has a run block');
    const stepScript = runMatch[1];

    const box = join(dir, 'build-ipa-step');
    const bin = join(box, 'bin');
    const sudoLog = join(box, 'sudo.log');
    const ghOut = join(box, 'gh-output');
    const ghEnv = join(box, 'gh-env');
    mkdirSync(bin, { recursive: true });
    writeFileSync(sudoLog, '');
    writeFileSync(ghOut, '');
    writeFileSync(ghEnv, '');
    writeFileSync(join(bin, 'sudo'), `#!${process.execPath}\nrequire('node:fs').appendFileSync(process.env.SUDO_LOG, process.argv.slice(2).join(' ') + '\\n');\nprocess.exit(0);\n`, { mode: 0o755 });

    const res = spawnSync('bash', ['-e', '-c', stepScript], {
      cwd: root,
      encoding: 'utf8',
      env: {
        ...process.env,
        PATH: `${bin}:${process.env.PATH}`,
        SUDO_LOG: sudoLog,
        GITHUB_OUTPUT: ghOut,
        GITHUB_ENV: ghEnv,
        GITHUB_STEP_SUMMARY: join(box, 'summary.md'),
      },
    });
    const sudoCalls = readFileSync(sudoLog, 'utf8').trim();
    if (res.status === 0) {
      // Only possible on a host that genuinely has the pinned stable Xcode 27.2 (27B52) installed.
      assert.match(readFileSync(ghOut, 'utf8'), /xcode-build=27B52/);
      assert.match(readFileSync(ghOut, 'utf8'), /sdk-build=24B8118/);
      assert.match(sudoCalls, /^xcode-select -s /);
    } else {
      assert.equal(res.status, 1, res.stdout + res.stderr);
      assert.match(res.stderr, /Blocked external release build|No Xcode\.app installations found/);
      assert.equal(sudoCalls, '', 'build-ipa must fail closed before calling sudo xcode-select');
    }
  });

  await t.test('publish-rolling.sh blocks a beta-SDK IPA before creating tags or releases', () => {
    const box = join(dir, 'rolling');
    const bin = join(box, 'bin');
    const src = join(box, 'src');
    const repo = join(box, 'repo');
    const calls = join(box, 'calls');
    mkdirSync(bin, { recursive: true });
    mkdirSync(src, { recursive: true });
    mkdirSync(join(repo, 'deploy/cf-relay'), { recursive: true });
    writeFileSync(join(repo, 'deploy/cf-relay/worker.js'), '// fixture\n');
    writeFileSync(join(src, 'Poki-signing.zip'), 'fixture');
    writeFileSync(calls, '');
    writeFileSync(join(bin, 'gh'), `#!${process.execPath}\nrequire('node:fs').appendFileSync(process.env.CALLS, 'gh ' + process.argv.slice(2).join(' ') + '\\n');\nprocess.exit(0);\n`, { mode: 0o755 });
    writeFileSync(join(bin, 'git'), `#!/bin/bash\necho "git $*" >> "$CALLS"\ncase "$1" in rev-parse) echo "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" ;; config|ls-remote|tag|push|log) ;; *) exit 1 ;; esac\n`, { mode: 0o755 });

    execFileSync('cp', [betaIpa, join(src, 'Poki-external-unsigned.ipa')]);
    const blocked = spawnSync('bash', [join(root, '.github/scripts/publish-rolling.sh'), 'prealpha', '0.5.4', '3043', src], {
      cwd: repo,
      encoding: 'utf8',
      env: { ...process.env, CALLS: calls, GITHUB_REPOSITORY: 'example/poki', GITHUB_RUN_ID: '1', PATH: `${bin}:${process.env.PATH}` },
    });
    assert.equal(blocked.status, 1, blocked.stdout + blocked.stderr);
    assert.match(blocked.stderr, /27C5020n|24C5037e/);
    const ran = readFileSync(calls, 'utf8');
    assert.doesNotMatch(ran, /git push|gh release/);
  });

  await t.test('promote-alpha and promote-alpha-fast reject a reused beta-SDK Pre-alpha IPA', () => {
    for (const wfName of ['promote-alpha', 'promote-alpha-fast']) {
      const wf = readRepoFile(`.github/workflows/${wfName}.yml`);
      assert.match(wf, /config\/release-toolchain\.json/, `${wfName} must sparse-checkout config/release-toolchain.json`);
      assert.match(wf, /scripts\/release\/release-toolchain\.py/, `${wfName} must sparse-checkout release-toolchain.py`);

      const step = wf.split("\n      - name: The pre-alpha's IPA\n")[1].split('\n      - name:')[0];
      const box = join(dir, wfName);
      const bin = join(box, 'bin');
      mkdirSync(bin, { recursive: true });
      symlinkSync(root, join(box, 'pipeline'), 'dir');
      writeFileSync(join(bin, 'gh'), `#!${process.execPath}
const fs = require('node:fs');
const args = process.argv.slice(2);
if (args[0] === 'run' && args[1] === 'download') {
  const outDir = args[args.indexOf('--dir') + 1];
  fs.mkdirSync(outDir, { recursive: true });
  fs.copyFileSync(process.env.FIXTURE_IPA, outDir + '/Poki-external-unsigned.ipa');
  process.exit(0);
}
process.exit(1);
`, { mode: 0o755 });

      const envBase = {
        ...process.env,
        PATH: `${bin}:${process.env.PATH}`,
        RUN_ID: '123',
        IPA_SHA: '',
        VERSION: '0.5.4',
        BUILD: '3043',
        GITHUB_STEP_SUMMARY: join(box, 'summary.md'),
      };
      const rejected = spawnSync('bash', ['-e', '-c', stepCommands(step)], {
        cwd: box,
        encoding: 'utf8',
        env: { ...envBase, FIXTURE_IPA: betaIpa },
      });
      assert.notEqual(rejected.status, 0, `${wfName} must reject beta-SDK IPA`);
      assert.match(rejected.stdout + rejected.stderr, /27C5020n|24C5037e/);

      const accepted = spawnSync('bash', ['-e', '-c', stepCommands(step)], {
        cwd: box,
        encoding: 'utf8',
        env: { ...envBase, FIXTURE_IPA: stableIpa },
      });
      assert.equal(accepted.status, 0, `${wfName} should accept stable-SDK IPA: ${accepted.stdout}${accepted.stderr}`);
    }
  });

  await t.test('publish-promotion rejects a beta-SDK IPA on Stable promotion even when BUILD is empty', () => {
    const wf = readRepoFile('.github/workflows/publish-promotion.yml');
    assert.match(wf, /config\/release-toolchain\.json/, 'publish-promotion must sparse-checkout config/release-toolchain.json');
    assert.match(wf, /scripts\/release\/release-toolchain\.py/, 'publish-promotion must sparse-checkout release-toolchain.py');

    const step = wf.split("\n      - name: The promoted build's files\n")[1].split('\n      - name:')[0];
    const box = join(dir, 'stable-promo');
    const bin = join(box, 'bin');
    mkdirSync(bin, { recursive: true });
    mkdirSync(join(box, 'deploy/cf-relay'), { recursive: true });
    writeFileSync(join(box, 'deploy/cf-relay/worker.js'), '// fixture\n');
    symlinkSync(root, join(box, 'pipeline'), 'dir');
    writeFileSync(join(bin, 'gh'), `#!${process.execPath}
const fs = require('node:fs');
const args = process.argv.slice(2);
if (args[0] === 'release' && args[1] === 'download') {
  const outDir = args[args.indexOf('--dir') + 1];
  fs.mkdirSync(outDir, { recursive: true });
  fs.copyFileSync(process.env.FIXTURE_IPA, outDir + '/Poki-external-0.5.4-3043.ipa');
  fs.writeFileSync(outDir + '/Poki-signing.zip', 'fixture');
  process.exit(0);
}
process.exit(1);
`, { mode: 0o755 });

    const envBase = {
      ...process.env,
      PATH: `${bin}:${process.env.PATH}`,
      CHANNEL: 'stable',
      LABEL: '0.5.4',
      BASE: '0.5.4',
      BUILD: '',
      SOURCE: 'app-0.5.4-beta.1',
      GITHUB_STEP_SUMMARY: join(box, 'summary.md'),
    };
    const rejected = spawnSync('bash', ['-e', '-c', stepCommands(step)], {
      cwd: box,
      encoding: 'utf8',
      env: { ...envBase, FIXTURE_IPA: betaIpa },
    });
    assert.notEqual(rejected.status, 0, 'Stable promotion must reject beta-SDK IPA even when BUILD is empty');
    assert.match(rejected.stdout + rejected.stderr, /27C5020n|24C5037e/);

    const accepted = spawnSync('bash', ['-e', '-c', stepCommands(step)], {
      cwd: box,
      encoding: 'utf8',
      env: { ...envBase, FIXTURE_IPA: stableIpa },
    });
    assert.equal(accepted.status, 0, `Stable promotion should accept stable-SDK IPA: ${accepted.stdout}${accepted.stderr}`);
  });

  await t.test('publish-promotion rejects a beta-SDK IPA on Beta promotion before packaging dist', () => {
    const wf = readRepoFile('.github/workflows/publish-promotion.yml');
    const step = wf.split("\n      - name: The promoted build's files\n")[1].split('\n      - name:')[0];
    const box = join(dir, 'beta-promo');
    const bin = join(box, 'bin');
    mkdirSync(bin, { recursive: true });
    mkdirSync(join(box, 'deploy/cf-relay'), { recursive: true });
    writeFileSync(join(box, 'deploy/cf-relay/worker.js'), '// fixture\n');
    symlinkSync(root, join(box, 'pipeline'), 'dir');
    writeFileSync(join(bin, 'gh'), `#!${process.execPath}
const fs = require('node:fs');
const args = process.argv.slice(2);
if (args[0] === 'release' && args[1] === 'view') process.exit(1);
if (args[0] === 'run' && args[1] === 'list') { console.log('700'); process.exit(0); }
if (args[0] === 'run' && args[1] === 'download') {
  const outDir = args[args.indexOf('--dir') + 1];
  fs.mkdirSync(outDir, { recursive: true });
  fs.copyFileSync(process.env.FIXTURE_IPA, outDir + '/Poki-external-unsigned.ipa');
  fs.writeFileSync(outDir + '/Poki-signing.zip', 'fixture');
  process.exit(0);
}
process.exit(1);
`, { mode: 0o755 });

    const rejected = spawnSync('bash', ['-e', '-c', stepCommands(step)], {
      cwd: box,
      encoding: 'utf8',
      env: {
        ...process.env,
        PATH: `${bin}:${process.env.PATH}`,
        CHANNEL: 'beta',
        LABEL: '0.5.4-beta.1',
        BASE: '0.5.4',
        BUILD: '3043',
        SOURCE: 'app-0.5.4-alpha.3043',
        SHA: '1234567890abcdef1234567890abcdef12345678',
        GITHUB_SHA: '1234567890abcdef1234567890abcdef12345678',
        GITHUB_STEP_SUMMARY: join(box, 'summary.md'),
        FIXTURE_IPA: betaIpa,
      },
    });
    assert.notEqual(rejected.status, 0, 'Beta promotion must reject a beta-SDK IPA');
    assert.match(rejected.stdout + rejected.stderr, /27C5020n|24C5037e/);
  });

  await t.test('channel-release.yml verifies IPA toolchain before publishing any fallback tag release', () => {
    const wf = readRepoFile('.github/workflows/channel-release.yml');
    const step = wf.split('\n      - name: Publish the release\n')[1];
    const box = join(dir, 'channel-release');
    const bin = join(box, 'bin');
    const calls = join(box, 'calls');
    mkdirSync(bin, { recursive: true });
    mkdirSync(join(box, 'app'), { recursive: true });
    mkdirSync(join(box, 'deploy/cf-relay'), { recursive: true });
    symlinkSync(join(root, 'scripts'), join(box, 'scripts'), 'dir');
    symlinkSync(join(root, 'config'), join(box, 'config'), 'dir');
    writeFileSync(join(box, 'deploy/cf-relay/worker.js'), '// fixture\n');
    writeFileSync(join(box, 'app/Poki-signing.zip'), 'fixture');
    writeFileSync(calls, '');
    writeFileSync(join(bin, 'gh'), `#!${process.execPath}\nrequire('node:fs').appendFileSync(process.env.CALLS, 'gh ' + process.argv.slice(2).join(' ') + '\\n');\nprocess.exit(0);\n`, { mode: 0o755 });
    execFileSync('cp', [betaIpa, join(box, 'app/Poki-external-unsigned.ipa')]);

    const rejected = spawnSync('bash', ['-e', '-c', stepCommands(step)], {
      cwd: box,
      encoding: 'utf8',
      env: {
        ...process.env,
        CALLS: calls,
        PATH: `${bin}:${process.env.PATH}`,
        VERSION: '0.5.4',
        BUILD: '3043',
        CHANNEL: 'alpha',
        TITLE: 'Alpha',
        GITHUB_REF_NAME: 'app-0.5.4-alpha.3043',
        GITHUB_REPOSITORY: 'example/poki',
        GITHUB_STEP_SUMMARY: join(box, 'summary.md'),
      },
    });
    assert.notEqual(rejected.status, 0, 'channel-release.yml must reject beta-SDK IPA before publishing');
    assert.match(rejected.stdout + rejected.stderr, /27C5020n|24C5037e/);
    assert.equal(readFileSync(calls, 'utf8'), '', 'gh release must not be called when IPA toolchain verification fails');
  });

  await t.test('prealpha.yml publish-hotfix verifies hotfix IPA toolchain before recording provenance', () => {
    const wf = readRepoFile('.github/workflows/prealpha.yml');
    assert.match(wf, /config\/release-toolchain\.json/, 'prealpha publish-hotfix must sparse-checkout config/release-toolchain.json');
    assert.match(wf, /scripts\/release\/release-toolchain\.py/, 'prealpha publish-hotfix must sparse-checkout release-toolchain.py');

    const step = wf.split('\n      - name: Verify and record the hotfix IPA\n')[1].split('\n      - uses:')[0];
    const box = join(dir, 'hotfix-verify');
    const appDir = join(box, 'app');
    const sourceDir = join(box, 'source');
    const tempDir = join(box, 'runner-temp');
    const bin = join(box, 'bin');
    mkdirSync(appDir, { recursive: true });
    mkdirSync(sourceDir, { recursive: true });
    mkdirSync(tempDir, { recursive: true });
    mkdirSync(bin, { recursive: true });
    symlinkSync(root, join(box, 'pipeline'), 'dir');
    const sha = '1234567890abcdef1234567890abcdef12345678';
    writeFileSync(join(bin, 'git'), `#!/bin/bash\n[ "$1" = rev-parse ] && echo "${sha}"\n`, { mode: 0o755 });

    const runWith = ipaPath => {
      execFileSync('cp', [ipaPath, join(appDir, 'Poki-external-unsigned.ipa')]);
      const sum = execFileSync('shasum', ['-a', '256', 'Poki-external-unsigned.ipa'], { cwd: appDir, encoding: 'utf8' });
      writeFileSync(join(appDir, 'SHA256SUMS'), sum);
      return spawnSync('bash', ['-e', '-c', stepCommands(step)], {
        cwd: appDir,
        encoding: 'utf8',
        env: {
          ...process.env,
          PATH: `${bin}:${process.env.PATH}`,
          SOURCE_SHA: sha,
          VERSION: '0.5.4',
          BUILD: '3043',
          RUNNER_TEMP: tempDir,
          GITHUB_STEP_SUMMARY: join(box, 'summary.md'),
        },
      });
    };

    const rejected = runWith(betaIpa);
    assert.notEqual(rejected.status, 0, 'publish-hotfix must reject a beta-SDK hotfix IPA');
    assert.match(rejected.stdout + rejected.stderr, /27C5020n|24C5037e/);

    const accepted = runWith(stableIpa);
    assert.equal(accepted.status, 0, `publish-hotfix should accept a stable-SDK hotfix IPA: ${accepted.stdout}${accepted.stderr}`);
  });

  await t.test('prealpha.yml build-hotfix overlays trusted build-ipa and toolchain guard from main onto older hotfix commits', () => {
    const wf = readRepoFile('.github/workflows/prealpha.yml');
    const job = wf.split('\n  build-hotfix:\n')[1].split(/\n  \S/, 1)[0];
    const steps = job.split('\n      - ').slice(1);
    const checkouts = steps.filter(step => /^(?: {8})?uses: actions\/checkout@/m.test(step));
    assert.ok(checkouts.length >= 2, 'build-hotfix must check out both the hotfix commit and the trusted workflow pipeline');

    const pipelineCheckout = checkouts[1];
    assert.match(pipelineCheckout, /ref:\s*\$\{\{\s*github\.sha\s*\}\}/, 'trusted pipeline checkout must pin github.sha');
    assert.match(pipelineCheckout, /sparse-checkout-cone-mode:\s*false/, 'file-level sparse-checkout must disable cone mode');
    const pathMatch = pipelineCheckout.match(/path:\s*(\S+)/);
    assert.ok(pathMatch, 'trusted pipeline checkout must use a dedicated path');
    const pipelineDir = pathMatch[1];
    const sparseMatch = pipelineCheckout.match(/sparse-checkout:\s*\|\n((?: {12}.+\n)+)/);
    assert.ok(sparseMatch, 'trusted pipeline checkout must declare sparse-checkout paths');
    const sparsePaths = sparseMatch[1].trim().split('\n').map(line => line.trim());
    const normalizedSparse = sparsePaths.map(p => p.replace(/^\/+|\/+$/g, ''));
    for (const needed of [
      '.github/actions/build-ipa',
      'config/release-toolchain.json',
      'scripts/release/release-toolchain.py',
      'native/ios-app/scripts/package-app.sh',
    ]) {
      assert.ok(normalizedSparse.includes(needed), `build-hotfix sparse-checkout must include ${needed}`);
    }

    const overlayStep = steps.find(step => step.includes('Overlay trusted release build pipeline'));
    assert.ok(overlayStep, 'build-hotfix must overlay the trusted pipeline before invoking build-ipa');
    const buildIpaIdx = steps.findIndex(step => step.includes('uses: ./.github/actions/build-ipa'));
    const overlayIdx = steps.indexOf(overlayStep);
    assert.ok(overlayIdx >= 0 && buildIpaIdx > overlayIdx, 'overlay must run before ./.github/actions/build-ipa');

    // Replay against a real Git repo whose hotfix commit carries the old directory-glob action
    // and lacks config/release-toolchain.json, scripts/release/release-toolchain.py, and codex-voice.
    const replayRoot = join(dir, 'hotfix-overlay-replay');
    const originRepo = join(replayRoot, 'origin');
    const workDir = join(replayRoot, 'workspace');
    mkdirSync(originRepo, { recursive: true });
    mkdirSync(workDir, { recursive: true });
    const git = (cwd, ...args) => execFileSync('git', ['-C', cwd, ...args], { encoding: 'utf8' }).trim();
    const commit = msg => git(originRepo, '-c', 'user.name=Fixture', '-c', 'user.email=fixture@example.test', '-c', 'commit.gpgSign=false', 'commit', '-qm', msg);

    git(originRepo, 'init', '-q', '-b', 'main');
    mkdirSync(join(originRepo, '.github/actions/build-ipa'), { recursive: true });
    mkdirSync(join(originRepo, 'native/ios-app/scripts'), { recursive: true });
    mkdirSync(join(originRepo, 'native/ios-app/Poki'), { recursive: true });
    writeFileSync(join(originRepo, '.github/actions/build-ipa/action.yml'), 'name: Old\nruns:\n  using: composite\n  steps:\n    - shell: bash\n      run: ls -d /Applications/Xcode_*.app | grep -v -i beta | sort -V | tail -1\n');
    writeFileSync(join(originRepo, 'native/ios-app/scripts/package-app.sh'), '#!/bin/bash\necho old-packager\n', { mode: 0o755 });
    writeFileSync(join(originRepo, 'native/ios-app/Poki/App.swift'), '// base\n');
    git(originRepo, 'add', '.');
    commit('old release base');

    git(originRepo, 'branch', 'hotfix/0.4.8');
    // Advance main with the trusted toolchain guard from this working tree.
    for (const rel of [
      '.github/actions/build-ipa/action.yml',
      'config/release-toolchain.json',
      'scripts/release/release-toolchain.py',
      'native/ios-app/scripts/package-app.sh',
    ]) {
      mkdirSync(dirname(join(originRepo, rel)), { recursive: true });
      writeFileSync(join(originRepo, rel), readFileSync(join(root, rel)));
    }
    git(originRepo, 'add', '.');
    commit('main trusted release toolchain guard');
    const mainSha = git(originRepo, 'rev-parse', 'HEAD');

    git(originRepo, 'switch', '-q', 'hotfix/0.4.8');
    writeFileSync(join(originRepo, 'native/ios-app/Poki/App.swift'), '// hotfix-fix\n');
    git(originRepo, 'add', '.');
    commit('hotfix app fix');
    const hotfixSha = git(originRepo, 'rev-parse', 'HEAD');

    // Step 1: check out hotfix commit into workspace root.
    git(workDir, 'init', '-q');
    git(workDir, 'fetch', '--quiet', '--no-tags', originRepo, hotfixSha);
    git(workDir, 'switch', '-q', '--detach', 'FETCH_HEAD');

    // Step 2: count hotfix commits using the workflow's real step.
    const countStep = steps.find(step => /^(?: {8})?id: number$/m.test(step));
    const ghOut = join(replayRoot, 'outputs');
    writeFileSync(ghOut, '');
    const countRes = spawnSync('bash', ['-e', '-c', stepCommands(countStep)], {
      cwd: workDir,
      encoding: 'utf8',
      env: { ...process.env, GITHUB_OUTPUT: ghOut, GITHUB_STEP_SUMMARY: join(replayRoot, 'summary.md') },
    });
    assert.equal(countRes.status, 0, countRes.stdout + countRes.stderr);
    assert.equal(readFileSync(ghOut, 'utf8').trim(), 'build=2');

    // Step 3: sparse-checkout ONLY the declared sparsePaths from mainSha into pipelineDir.
    const pipePath = join(workDir, pipelineDir);
    mkdirSync(pipePath, { recursive: true });
    git(pipePath, 'init', '-q');
    git(pipePath, 'sparse-checkout', 'init', '--no-cone');
    git(pipePath, 'sparse-checkout', 'set', ...sparsePaths);
    git(pipePath, 'fetch', '--quiet', '--depth=1', '--no-tags', originRepo, mainSha);
    git(pipePath, 'switch', '-q', '--detach', 'FETCH_HEAD');

    // Step 4: execute the real overlay step from prealpha.yml.
    const overlayRes = spawnSync('bash', ['-e', '-c', stepCommands(overlayStep)], {
      cwd: workDir,
      encoding: 'utf8',
    });
    assert.equal(overlayRes.status, 0, overlayRes.stdout + overlayRes.stderr);

    // Hotfix app source stays intact, while build-ipa, packager, and toolchain verifier come from main.
    assert.ok(!existsSync(pipePath), 'overlay step must remove temporary pipeline checkout');
    assert.equal(readFileSync(join(workDir, 'native/ios-app/Poki/App.swift'), 'utf8'), '// hotfix-fix\n');
    const overlaidAction = readFileSync(join(workDir, '.github/actions/build-ipa/action.yml'), 'utf8');
    assert.doesNotMatch(overlaidAction, /ls -d \/Applications\/Xcode_\*\.app/);
    assert.match(overlaidAction, /scripts\/release\/release-toolchain\.py select-xcode/);
    const overlaidPackager = readFileSync(join(workDir, 'native/ios-app/scripts/package-app.sh'), 'utf8');
    assert.match(overlaidPackager, /--verify-release-toolchain/);

    // Step 5: execute the overlaid Codex Voice step on the older hotfix workspace lacking codex-voice.
    const codexVoiceStep = overlaidAction.split('\n    - name: Codex Voice (Rust static library for the phone)\n')[1].split('\n    - name:')[0];
    const codexRunMatch = codexVoiceStep.match(/\n {6}run: \|\n([\s\S]+)$/);
    assert.ok(codexRunMatch, 'overlaid build-ipa Codex Voice step has a run block');
    const codexRes = spawnSync('bash', ['-e', '-c', codexRunMatch[1]], { cwd: workDir, encoding: 'utf8' });
    assert.equal(codexRes.status, 0, codexRes.stdout + codexRes.stderr);
    assert.match(codexRes.stdout, /Codex Voice not present on this commit; skipping/);

    // Run the overlaid verifier against a runner containing stable 27.2 + symlinked 27.3 beta.
    const fakeApps = join(replayRoot, 'Applications');
    const fakeBin = join(replayRoot, 'bin');
    mkdirSync(fakeApps, { recursive: true });
    const stable = makeXcodeBundle(fakeApps, 'Xcode_27.2.app', {
      version: '27.2', build: '27B52', dtXcode: '2720', sdkVersion: '27.2', sdkBuild: '24B8118',
    });
    makeXcodeBundle(fakeApps, 'Xcode_27.3_beta.app', {
      version: '27.3', build: '27C5020n', dtXcode: '2730', sdkVersion: '27.3', sdkBuild: '24C5037e',
    });
    symlinkSync('Xcode_27.3_beta.app', join(fakeApps, 'Xcode_27.3.app'));
    makeToolchainStubs(fakeBin, { defaultDeveloperDir: stable.dev });

    const sel = spawnSync('python3', [
      join(workDir, 'scripts/release/release-toolchain.py'),
      'select-xcode',
      '--applications-dir', fakeApps,
      '--manifest', join(workDir, 'config/release-toolchain.json'),
      '--format', 'json',
    ], { encoding: 'utf8', env: { PATH: `${fakeBin}:/usr/bin:/bin` } });
    assert.equal(sel.status, 0, sel.stdout + sel.stderr);
    const chosen = JSON.parse(sel.stdout);
    assert.equal(chosen.xcode_build, '27B52');
    assert.equal(chosen.sdk_build, '24B8118');
    assert.equal(chosen.developer_dir, realpathSync(stable.dev));
  });
});
