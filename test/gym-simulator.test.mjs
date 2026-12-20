import test from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const selector = fileURLToPath(new URL('../.github/scripts/select-gym-simulator.py', import.meta.url));
const runtime = 'com.apple.CoreSimulator.SimRuntime.';
const phone = (name, udid, deviceTypeIdentifier) => ({ name, udid, deviceTypeIdentifier });

function select(sdk, devices) {
  return spawnSync('python3', [selector, sdk], {
    input: JSON.stringify({ devices }),
    encoding: 'utf8',
  });
}

test('Gym ignores device-specific and non-iOS keys and finds a compatible iPhone Pro', () => {
  const result = select('27.2', {
    [`${runtime}iOS-27-2-iOS-iPhone19`]: [phone('iPhone 19 Pro', 'device-specific')],
    [`${runtime}iOS-iPhone19`]: [],
    [`${runtime}watchOS-27-2`]: [],
    [`${runtime}iOS-27-3`]: [phone('iPhone 19 Pro', 'newer-minor')],
    [`${runtime}iOS-27-2-1`]: [phone('iPhone 19 Pro', 'newer-patch')],
    [`${runtime}iOS-27-1`]: [phone('iPhone 19 Pro', 'older')],
    [`${runtime}iOS-27-2-0`]: [
      phone('iPhone 19 Pro Max', 'pro-max'),
      phone('iPhone 19 Pro', 'compatible', 'com.apple.CoreSimulator.SimDeviceType.iPhone-19-Pro'),
    ],
  });
  assert.equal(result.status, 0, result.stderr);
  assert.equal(result.stdout.trim(), 'compatible');
});

test('Gym falls back to the newest compatible iPhone when no non-Max Pro is available', () => {
  const result = select('27.10.1', {
    [`${runtime}iOS-27-9`]: [phone('iPhone 19', 'older')],
    [`${runtime}iOS-27-10-1`]: [phone('iPhone 19', 'compatible')],
    [`${runtime}iOS-27-10-2`]: [phone('iPhone 19', 'newer')],
  });
  assert.equal(result.status, 0, result.stderr);
  assert.equal(result.stdout.trim(), 'compatible');
});

test('Gym reports when no compatible iPhone can be booted', () => {
  const result = select('27.2', {
    [`${runtime}iOS-27-2`]: [phone('iPad Pro', 'tablet')],
    [`${runtime}iOS-27-3`]: [phone('iPhone 19 Pro', 'newer')],
  });
  assert.equal(result.status, 1);
  assert.equal(result.stdout, '');
  assert.match(result.stderr, /No available iPhone simulator at or below SDK 27\.2/);
});
