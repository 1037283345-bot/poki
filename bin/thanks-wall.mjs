#!/usr/bin/env node
// Adapted from all-contributors/cli at commit ea23f04fd76498dd7c21717d715119d337e54012:
// src/generate/index.js (chunk, formatLine, generateContributorsList, injectListBetweenTags)
// and src/generate/format-contributor.js (avatar block template, formatAvatarUrl).
// MIT License (MIT) Copyright (c) 2016 Kent C. Dodds, 2019 Jake Bolam, 2020 Maximilian Berkmann.
// Full license text: third_party/LICENSE.all-contributors-cli
import { spawnSync } from 'node:child_process';
import { readFileSync, writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const repo = 'JosssphZhou/poki';
const root = join(dirname(fileURLToPath(import.meta.url)), '..');
const files = ['CONTRIBUTING.md'];
const start = '<!-- THANKS-WALL:START -->';
const end = '<!-- THANKS-WALL:END -->';
const perLine = 5;
const imageSize = 80;
// Listed first, in this order; everyone else follows alphabetically.
// ZhehanZhang was the first outside contributor.
const pinned = ['ZhehanZhang'];
// Who is on the wall is decided in scripts/contributors.curated.json: everyone counted or community.
const curated = JSON.parse(readFileSync(join(root, 'scripts/contributors.curated.json'), 'utf8'));
const listed = new Set(Object.entries(curated).filter(([, entry]) => ['counted', 'community'].includes(entry.status)).map(([login]) => login));

// PR #166 records #69 and #70. Its merged README pins the login and avatar ID:
// https://github.com/JosssphZhou/poki/blob/2c48344abfe19a3203c09220c9435f6454ce69d6/README.md
const historical = {
  login: 'owensn951954688',
  id: 312761798,
  html_url: 'https://github.com/owensn951954688',
  avatar_url: 'https://avatars.githubusercontent.com/u/312761798?v=4',
};

const usage = `Usage: node bin/thanks-wall.mjs [--check | --print]
Rebuild the thanks wall in CONTRIBUTING.md from the people counted or marked community in scripts/contributors.curated.json,
with avatars from the issues and pull requests on ${repo}.
  (no flag)  rewrite the list between the THANKS-WALL markers in CONTRIBUTING.md
  --check    exit 1 if the list is out of date
  --print    print the generated list without touching files
Requires an authenticated GitHub CLI (gh).`;

function gh(path, ...flags) {
  const result = spawnSync('gh', ['api', ...flags, path], { encoding: 'utf8', maxBuffer: 64 * 1024 * 1024 });
  if (!result.error && result.status === 1 && /^users?\//.test(path) && result.stderr.trim() === 'gh: Not Found (HTTP 404)') {
    const body = JSON.parse(result.stdout);
    if (body.status === '404' && body.message === 'Not Found') return undefined;
  }
  if (result.error || result.status !== 0) throw new Error(`gh api ${path} failed: ${(result.stderr || result.error?.message || '').trim()}`);
  return JSON.parse(result.stdout);
}

function verifyIdentity(user) {
  const { login, id, html_url, avatar_url } = historical;
  if (user.login.toLowerCase() !== login && user.id !== id) return;
  if (user.login !== login || user.id !== id || user.html_url !== html_url || user.avatar_url !== avatar_url) {
    throw new Error(`Conflicting GitHub identity for ${login}`);
  }
}

function hasHistoricalCard(section, size) {
  const { login, id, html_url, avatar_url } = historical;
  const card = formatPerson({ display: login, profile: html_url, avatar: avatar_url }, size);
  const lines = section.trim().split(/\r?\n/).map(line => line.trim()).filter(Boolean);
  if (lines[0] !== '<table>' || lines.at(-1) !== '</table>') return false;

  const mentionsIdentity = text => text.toLowerCase().includes(login) || text.includes(`/u/${id}`);
  const matches = lines.filter(mentionsIdentity);
  if (matches.length !== 1) return false;
  const cell = matches[0].match(/^<td align="center" valign="top" width="\d+%">(.*)<\/td>$/);
  if (!cell || !cell[1].startsWith(card)) return false;
  const suffix = cell[1].slice(card.length);
  if (suffix && (!suffix.startsWith('<br />') || mentionsIdentity(suffix))) return false;
  return lines.every(line => /^<\/?(?:table|tbody|tr)>$/.test(line) || /^<td .*<\/td>$/.test(line));
}

function historicalProfile(login) {
  if (login !== historical.login) return;
  const { status, basis, display = login } = curated[login];
  if (status !== 'counted' || display !== login || !Array.isArray(basis) || !basis.includes('#69') || !basis.includes('#70')) return;
  if (gh(`user/${historical.id}`) !== undefined) return;

  const wall = readFileSync(join(root, 'CONTRIBUTING.md'), 'utf8');
  const markers = ['<!-- CORE-CONTRIBUTORS:START -->', '<!-- CORE-CONTRIBUTORS:END -->', start, end];
  const active = wall.replace(/<!--[\s\S]*?-->/g, comment => markers.includes(comment) ? comment : '');
  const [coreStart, coreEnd, thanksStart, thanksEnd] = markers.map(marker => active.indexOf(marker));
  if (markers.some(marker => wall.indexOf(marker) !== wall.lastIndexOf(marker))) return;
  if (!(0 <= coreStart && coreStart < coreEnd && coreEnd < thanksStart && thanksStart < thanksEnd)) return;
  if (!hasHistoricalCard(active.slice(coreStart + markers[0].length, coreEnd), 120)) return;
  if (!hasHistoricalCard(active.slice(thanksStart + start.length, thanksEnd), imageSize)) return;
  return historical;
}

function people() {
  const owner = gh(`repos/${repo}`).owner.login;
  const byLogin = new Map();
  for (const item of gh(`repos/${repo}/issues?state=all&per_page=100`, '--paginate', '--slurp').flat()) {
    const user = item.user;
    if (!user) continue;
    verifyIdentity(user);
    if (user.type === 'Bot' || user.login.endsWith('[bot]') || user.login === owner || !listed.has(user.login)) continue;
    byLogin.set(user.login, { login: user.login, display: curated[user.login].display ?? user.login, profile: user.html_url, avatar: user.avatar_url });
  }
  // Counted for work that leaves no trace in the repository (for example promotion on social media): take them from their profile.
  for (const login of [...listed].filter(login => !byLogin.has(login))) {
    const user = gh(`users/${login}`);
    const profile = user === undefined ? historicalProfile(login) : user;
    if (profile === undefined) continue;
    verifyIdentity(profile);
    if (profile.login === login) byLogin.set(login, { login, display: curated[login].display ?? login, profile: profile.html_url, avatar: profile.avatar_url });
  }
  const missing = [...listed].filter(login => !byLogin.has(login));
  if (missing.length) throw new Error(`No issue or pull request found for: ${missing.join(', ')}`);
  const rank = login => { const index = pinned.indexOf(login); return index === -1 ? pinned.length : index; };
  return [...byLogin.values()].sort((a, b) => rank(a.login) - rank(b.login) || a.login.localeCompare(b.login, 'en', { sensitivity: 'base' }));
}

function formatAvatarUrl(avatarUrl, size) {
  const url = new URL(avatarUrl);
  url.searchParams.set('size', String(size * 2));
  return url.toString();
}

function escapeName(name) {
  return name.replace(/\|/g, '&#124;').replace(/"/g, '&quot;').replace(/\*/g, '&#42;');
}

function formatPerson(person, size) {
  const name = escapeName(person.display);
  return `<a href="${person.profile}"><img src="${formatAvatarUrl(person.avatar, size)}" width="${size}" height="${size}" alt="${name}"/><br /><sub><b>${name}</b></sub></a>`;
}

function chunk(array, size) {
  const chunks = [];
  for (let i = 0; i < array.length; i += size) chunks.push(array.slice(i, i + size));
  return chunks;
}

function formatLine(cells) {
  const width = Math.floor((100 / perLine) * 100) / 100;
  const attributes = `align="center" valign="top" width="${width}%"`;
  return `<td ${attributes}>${cells.join(`</td>\n      <td ${attributes}>`)}</td>`;
}

function render(list) {
  if (!list.length) return '\n';
  const rows = chunk(list.map(person => formatPerson(person, imageSize)), perLine).map(formatLine).join('\n    </tr>\n    <tr>\n      ');
  return `\n<table>\n  <tbody>\n    <tr>\n      ${rows}\n    </tr>\n  </tbody>\n</table>\n`;
}

function inject(content, block, file) {
  const from = content.indexOf(start);
  const to = content.indexOf(end, from);
  if (from === -1 || to === -1) throw new Error(`${file} is missing the ${start} ... ${end} markers.`);
  return content.slice(0, from + start.length) + block + content.slice(to);
}

const args = process.argv.slice(2);
if (args.length > 1 || (args.length && !['--check', '--print', '--help', '-h'].includes(args[0]))) {
  console.error(usage);
  process.exit(1);
}
if (['--help', '-h'].includes(args[0])) {
  console.log(usage);
  process.exit(0);
}

try {
  const list = people();
  const block = render(list);
  if (args[0] === '--print') {
    process.stdout.write(block);
    process.exit(0);
  }
  const stale = [];
  for (const file of files) {
    const path = join(root, file);
    const before = readFileSync(path, 'utf8');
    const after = inject(before, block, file);
    if (before === after) continue;
    stale.push(file);
    if (args[0] !== '--check') writeFileSync(path, after);
  }
  const names = list.map(p => p.login).join(', ');
  if (args[0] === '--check') {
    if (stale.length) {
      console.error(`Thanks wall is out of date in ${stale.join(', ')}. Run node bin/thanks-wall.mjs to update it.\nCurrent list: ${names}`);
      process.exit(1);
    }
    console.log(`Thanks wall is up to date (${list.length}): ${names}`);
  } else {
    console.log(`${stale.length ? `Updated ${stale.join(', ')}` : 'No changes'}. Thanks wall (${list.length}): ${names}`);
  }
} catch (error) {
  console.error(error.message);
  process.exit(1);
}
