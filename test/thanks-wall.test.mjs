import test from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { copyFileSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

test('the thanks wall preserves a documented identity only after both GitHub lookups return 404', t => {
  const dir = mkdtempSync(join(tmpdir(), 'thanks-wall-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  mkdirSync(join(dir, 'bin'));
  mkdirSync(join(dir, 'scripts'));
  copyFileSync(new URL('../bin/thanks-wall.mjs', import.meta.url), join(dir, 'bin/thanks-wall.mjs'));
  const wall = readFileSync(new URL('../CONTRIBUTING.md', import.meta.url), 'utf8');
  const login = 'owensn951954688';
  const entry = { status: 'counted', basis: ['#69', '#70'] };
  writeFileSync(join(dir, 'bin/gh'), `#!/bin/sh
case "$*" in
  *issues*) echo "$ISSUES" ;;
  *repos/JosssphZhou/poki) echo '{"owner":{"login":"JosssphZhou"}}' ;;
  *users/*) reply="$BY_LOGIN" ;;
  *user/312761798) reply="$BY_ID" ;;
  *) exit 2 ;;
esac
case "$reply" in
  404) echo '{"message":"Not Found","status":"404"}'; echo 'gh: Not Found (HTTP 404)' >&2; exit 1 ;;
  429) echo '{"message":"Too many requests","status":"429"}'; echo 'gh: Too many requests (HTTP 429)' >&2; exit 1 ;;
  403) echo '{"message":"Forbidden","status":"403"}'; echo 'gh: Forbidden (HTTP 403)' >&2; exit 1 ;;
  '"timeout"') echo 'request timed out' >&2; exit 1 ;;
  ?*) echo "$reply" ;;
esac
`, { mode: 0o755 });

  function run({ curated = { [login]: entry }, content = wall, issues = [], byLogin = 404, byId = 404 } = {}, args = ['--print']) {
    writeFileSync(join(dir, 'scripts/contributors.curated.json'), JSON.stringify(curated));
    writeFileSync(join(dir, 'CONTRIBUTING.md'), content);
    return spawnSync(process.execPath, ['bin/thanks-wall.mjs', ...args], {
      cwd: dir, encoding: 'utf8',
      env: { PATH: join(dir, 'bin'), ISSUES: JSON.stringify([issues]), BY_LOGIN: JSON.stringify(byLogin), BY_ID: JSON.stringify(byId) },
    });
  }

  const result = run();
  assert.equal(result.status, 0, result.stderr);
  assert.ok(result.stdout.includes('href="https://github.com/owensn951954688"><img src="https://avatars.githubusercontent.com/u/312761798?v=4&size=160"'));
  assert.match(result.stdout, /<b>owensn951954688<\/b>/);

  const reused = { login, id: 42, html_url: 'https://github.com/' + login, avatar_url: 'https://avatars.githubusercontent.com/u/42' };
  const renamed = { login: 'new-name', id: 312761798 };
  for (const scenario of [
    { byLogin: 403 }, { byLogin: 'timeout' }, { byId: 429 }, { byId: 403 },
    { byLogin: reused }, { byId: renamed }, { issues: [{ user: reused }] }, { issues: [{ user: renamed }] },
    { curated: { unknown: entry } }, { curated: { [login]: { status: 'counted' } } },
  ]) {
    const failure = run(scenario);
    assert.equal(failure.status, 1, JSON.stringify(Object.keys(scenario)));
    assert.equal(failure.stdout, '');
  }

  const [core, thanks] = wall.split('\n').filter(line => line.includes(login));
  for (const [reason, content] of Object.entries({
    commented: wall.replace(core, `<!--\n${core}\n-->`),
    misplaced: wall.replace(core, '').replace(thanks, `${core}\n${thanks}`),
    duplicate: wall.replace(core, `${core}\n${core}`),
    name: wall.replace(`<b>${login}</b>`, '<b>other</b>'),
    alt: wall.replace(thanks, thanks.replace(`alt="${login}"`, 'alt="other"')),
    missing: wall.replace(thanks, ''),
    link: wall.replace(`github.com/${login}`, 'github.com/other'),
    avatar: wall.replace('u/312761798', 'u/42'),
    both: wall.replaceAll(`<b>${login}</b>`, '<b>other</b>').replaceAll(`alt="${login}"`, 'alt="other"'),
  })) {
    for (const args of [['--check'], ['--print'], []]) {
      const failure = run({ content }, args);
      const label = `${reason} ${args[0] ?? 'write'}`;
      assert.equal(failure.status, 1, label);
      assert.match(failure.stderr, /No issue or pull request found for: owensn951954688/, label);
      assert.equal(failure.stdout, '', label);
      assert.equal(readFileSync(join(dir, 'CONTRIBUTING.md'), 'utf8'), content, label);
    }
  }
});
