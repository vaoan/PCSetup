// Unit tests for youtube.js (pure helpers only: nothing here starts yt-dlp or ffmpeg).
//
// Run: node --test spotify-discord/tests
//
// The module reads YOUTUBE_COOKIES once at load, so it is pointed at a temp file before require().

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');

const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'yt-test-'));
const COOKIES = path.join(dir, 'youtube-cookies.txt');
process.env.YOUTUBE_COOKIES = COOKIES;
const yt = require('../youtube');

test.after(() => fs.rmSync(dir, { recursive: true, force: true }));

test('isYouTubeInput recognises links and yt: searches, nothing else', () => {
  for (const s of [
    'https://www.youtube.com/watch?v=dQw4w9WgXcQ',
    'youtube.com/watch?v=dQw4w9WgXcQ',
    'https://youtu.be/dQw4w9WgXcQ',
    'https://m.youtube.com/shorts/abc',
    'https://music.youtube.com/watch?v=abc&list=xyz',
    'https://www.youtube.com/playlist?list=PL123',
    'yt: never gonna give you up',
    'YouTube:rick',
  ]) assert.equal(yt.isYouTubeInput(s), true, s);
  for (const s of [
    'https://open.spotify.com/track/4uLU6hMCjMI75M1A2tKUQC',
    'spotify:track:4uLU6hMCjMI75M1A2tKUQC',
    'never gonna give you up',
    'https://notyoutube.com/watch?v=x',
  ]) assert.equal(yt.isYouTubeInput(s), false, s);
});

test('friendlyError: the bot check names the cookies (SD-015)', () => {
  const err = "ERROR: [youtube] abc: Sign in to confirm you're not a bot. Use --cookies";
  fs.rmSync(COOKIES, { force: true });
  assert.match(yt.friendlyError(err), /cookies are not installed/);
  fs.writeFileSync(COOKIES, '# Netscape HTTP Cookie File\n.youtube.com\tTRUE\t/\tTRUE\t0\tSAPISID\tx\n');
  assert.match(yt.friendlyError(err), /expired/);
  fs.writeFileSync(COOKIES, '');
  assert.equal(yt.hasCookies(), false, 'an empty cookies file is not installed cookies');
});

test('friendlyError: known YouTube refusals read as plain sentences', () => {
  assert.equal(yt.friendlyError('ERROR: [youtube] x: Private video. Sign in if you have access'), 'That video is private.');
  assert.equal(yt.friendlyError('ERROR: [youtube] x: Video unavailable'), 'That video is unavailable.');
});

test('friendlyError: the age gate is not mistaken for expired cookies (SD-023)', () => {
  const age = 'ERROR: [youtube] x: Sign in to confirm your age. This video may be inappropriate for some users.';
  for (const cookies of [true, false]) {
    if (cookies) fs.writeFileSync(COOKIES, 'jar'); else fs.rmSync(COOKIES, { force: true });
    assert.equal(yt.friendlyError(age), 'That video is age-restricted.');
  }
});

test('friendlyError: otherwise the last ERROR line, without its prefix, cut to 180 chars', () => {
  const stderr = 'WARNING: something\nERROR: [youtube] abc: first\nERROR: [generic] second problem\n';
  assert.equal(yt.friendlyError(stderr), 'second problem');
  assert.equal(yt.friendlyError('ERROR: ' + 'x'.repeat(500)).length, 180);
  assert.equal(yt.friendlyError(''), 'unknown error');
  assert.equal(yt.friendlyError('\nERROR: yt-dlp timed out'), 'yt-dlp timed out');
});

test('trackFromInfo builds a queue track and drops placeholders', () => {
  assert.equal(yt.trackFromInfo(null, 'a'), null);
  assert.equal(yt.trackFromInfo({ title: 'no id' }, 'a'), null);
  assert.equal(yt.trackFromInfo({ id: 'x', title: '[Private video]' }, 'a'), null);
  assert.equal(yt.trackFromInfo({ id: 'x', title: '[Deleted video]' }, 'a'), null);

  const t = yt.trackFromInfo({ id: 'dQw4w9WgXcQ', title: 'Song', channel: 'Chan', duration: 212.4,
    thumbnails: [{ url: 'small' }, {}, { url: 'big' }] }, 'heiner');
  assert.equal(t.source, 'youtube');
  assert.equal(t.uri, 'youtube:dQw4w9WgXcQ');
  assert.equal(t.url, 'https://www.youtube.com/watch?v=dQw4w9WgXcQ');
  assert.equal(t.durationMs, 212400);
  assert.equal(t.artists, 'Chan');
  assert.equal(t.albumArt, 'big');
  assert.equal(t.addedBy, 'heiner');

  const live = yt.trackFromInfo({ id: 'L', title: 'Stream', live_status: 'is_live', uploader: 'Up' }, 'a');
  assert.match(live.name, /LIVE$/);
  assert.equal(live.artists, 'Up');
  assert.equal(live.durationMs, 0);
  assert.equal(live.albumArt, 'https://i.ytimg.com/vi/L/hqdefault.jpg');
});

test('cookieSession: a private copy per run, written back only on success (SD-015)', () => {
  fs.writeFileSync(COOKIES, 'original');

  const ok = yt.cookieSession();
  assert.equal(ok.args[0], '--cookies');
  const tmp = ok.args[1];
  assert.notEqual(tmp, COOKIES, 'yt-dlp must never get the master file');
  assert.equal(fs.readFileSync(tmp, 'utf8'), 'original');
  fs.writeFileSync(tmp, 'refreshed by youtube');
  ok.finish(true);
  assert.equal(fs.readFileSync(COOKIES, 'utf8'), 'refreshed by youtube');
  assert.equal(fs.existsSync(tmp), false, 'the per-run copy is removed');
  ok.finish(true); // a second call is a no-op, not an error

  const bad = yt.cookieSession();
  fs.writeFileSync(bad.args[1], 'signed out');
  bad.finish(false);
  assert.equal(fs.readFileSync(COOKIES, 'utf8'), 'refreshed by youtube', 'a failed run must not replace a good jar');
  assert.equal(fs.existsSync(bad.args[1]), false);

  const leftovers = fs.readdirSync(dir).filter((f) => f.endsWith('.new'));
  assert.deepEqual(leftovers, [], 'the atomic write leaves no temp file behind');
});

test('cookieSession without cookies passes no --cookies', () => {
  fs.rmSync(COOKIES, { force: true });
  const s = yt.cookieSession();
  assert.deepEqual(s.args, []);
  s.finish(true);
});
