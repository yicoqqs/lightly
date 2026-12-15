import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import {runInNewContext} from 'node:vm';

// Run the production injection against an idle feed. Track complete passes
// over the feed without relying on timing or on a real third-party website.
const frames = [];
const events = new Map();
const videos = Array.from({length: 20}, () => ({readyState: 0, videoWidth: 0}));
let mutation;
let scans = 0;
const addEventListener = (name, fn) => events.set(name, fn);
const window = {addEventListener};
window.top = window;
const document = {
  addEventListener,
  documentElement: {},
  querySelectorAll(selector) {
    assert.equal(selector, 'video');
    scans++;
    return videos;
  },
};
const code = readFileSync(new URL('../native/web_video_controls.js', import.meta.url), 'utf8');
runInNewContext(code, {
  window, document, URL, crypto: {}, videoInfoOnly: true,
  location: new URL('https://example.invalid/feed'),
  requestAnimationFrame(callback) { frames.push(callback); },
  MutationObserver: class {
    constructor(fn) { mutation = fn; }
    observe() {}
  },
});
const initial = scans;
assert.ok(initial > 0);
for (let frame = 1; frame <= 20; frame++) {
  for (let i = 0; i < 25; i++) {
    events.get('scroll')();
    mutation();
  }
  assert.equal(frames.length, 1);
  frames.shift()();
  assert.equal(scans, initial * (frame + 1));
}
for (const event of ['playing', 'loadedmetadata', 'fullscreenchange']) {
  const before = scans;
  events.get(event)();
  assert.equal(scans, before + initial);
}
console.log('PASS: 1,000 scroll/mutation events in 20 frames, 20 video checks; media events immediate');
