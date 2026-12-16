// Run with node --test test/browser_login_suggestions_test.js.
const assert = require('node:assert/strict');
const { readFileSync } = require('node:fs');
const { join } = require('node:path');
const { test } = require('node:test');
const { createContext, Script } = require('node:vm');

const runner = name => readFileSync(join(__dirname, '../windows/runner', name), 'utf8');
const fields = runner('browser_login_fields.h').match(/kFindLoginUsername\[\] = R"JS\((.*?)\)JS";/s);
const script = runner('cef_browser.cpp').match(
  /kSaveLoginScript = std::string\(R"JS\((.*?)\)JS"\) \+ kFindLoginUsername \+ R"JS\((.*?)\)JS";/s,
);
const install = new Script(script[1] + fields[1] + script[2]);

function page() {
  class Target {
    listeners = {};
    addEventListener(type, handler) {
      (this.listeners[type] ??= []).push(handler);
    }
    fire(type, target, props = {}) {
      for (const fn of this.listeners[type] ?? []) {
        fn({ isTrusted: true, target, ...props });
      }
    }
  }
  const origin = 'https://example.invalid';
  const document = Object.assign(new Target(), {
    activeElement: null, hasFocus: () => true, hidden: false,
    URL: origin, baseURI: origin,
  });
  const form = { getAttribute: () => null };
  class HTMLInputElement {
    constructor(type) {
      Object.assign(this, { type, form, value: '', autocomplete: '', isConnected: true });
    }
    closest() { return null; }
    compareDocumentPosition() { return 4; }
    getAttribute() { return null; }
    getRootNode() { return document; }
    getClientRects() { return [{}]; }
    getBoundingClientRect() { return { left: 10, bottom: 20 }; }
  }
  const username = new HTMLInputElement('text');
  const password = new HTMLInputElement('password');
  Object.defineProperty(password, 'value', {
    get() { throw new Error('The suggestion UI must not read the password field'); },
  });
  form.elements = [username, password];
  const events = [];
  const window = Object.assign(new Target(), {
    document, URL, HTMLInputElement, Element: HTMLInputElement, location: { origin },
    Node: { DOCUMENT_POSITION_FOLLOWING: 4 },
    getComputedStyle: () => ({ visibility: 'visible' }), devicePixelRatio: 1, innerHeight: 600,
    clearDownloadSaveLogin(message) {
      const item = JSON.parse(message);
      if ('password' in item) events.push('unexpected');
      else if (item.choose && item.query === '') events.push('show');
      else if (item.dismissSuggestions) events.push('hide');
      else events.push('unexpected');
    },
  });
  window.top = window.window = window;
  const context = createContext(window);
  return {
    document, window, username, password, events,
    install: () => install.runInContext(context),
    ready: state => window.clearDownloadLoginReady(state),
    focus(field) {
      document.activeElement = field;
      document.fire('focusin', field);
    },
  };
}

test('password focus opens suggestions once, typing closes them', () => {
  const p = page();
  p.install();
  p.ready();
  p.focus(p.password);
  assert.deepEqual(p.events, ['show']);
  p.document.fire('input', p.password);
  assert.deepEqual(p.events, ['show', 'hide']);
  let consumed = false;
  p.document.fire('keydown', p.password, {
    key: 'ArrowDown', altKey: true, preventDefault() { consumed = true; },
  });
  assert.equal(consumed, true);
  assert.deepEqual(p.events, ['show', 'hide', 'show']);
});

test('one pointer activation opens once and a later click can reopen', () => {
  const p = page();
  p.install();
  p.ready();
  const click = () => {
    const fire = type => p.document.fire(type, p.password, { button: 0 });
    fire('pointerdown');
    fire('mousedown');
    if (p.document.activeElement !== p.password) p.focus(p.password);
    fire('pointerup');
    fire('mouseup');
    fire('click');
  };
  click();
  assert.deepEqual(p.events, ['show']);
  p.document.fire('keydown', p.password, { key: 'Escape' });
  click();
  assert.deepEqual(p.events, ['show', 'hide', 'show']);
});

test('focus before installation or during load is reconciled exactly once', () => {
  for (const early of [true, false]) {
    const p = page();
    if (early) p.focus(p.username);
    p.install();
    if (!early) p.focus(p.password);
    assert.deepEqual(p.events, []);
    p.ready();
    p.install();
    p.ready();
    assert.deepEqual(p.events, ['show']);
    p.document.fire('focusout', p.document.activeElement);
    p.focus(p.password);
    assert.deepEqual(p.events, ['show', 'hide', 'show']);
  }
});

test('a new focus while temporarily loading waits for readiness', () => {
  const p = page();
  p.install();
  p.ready();
  p.ready(false);
  p.focus(p.password);
  assert.deepEqual(p.events, []);
  p.ready();
  p.ready();
  assert.deepEqual(p.events, ['show']);
});

test('a delayed ready signal respects dismissal, blur and manual editing', () => {
  for (const type of ['focusout', 'blur', 'keydown', 'input']) {
    const p = page();
    p.install();
    p.focus(p.password);
    if (type === 'focusout') p.document.activeElement = null;
    if (type === 'blur') p.window.fire(type, p.window);
    else p.document.fire(type, p.password, { key: 'Escape' });
    p.ready();
    assert.deepEqual(p.events, [], type);
  }
});

test('inactive tabs and embedded frames cannot show suggestions', () => {
  const frame = page();
  frame.window.top = {};
  frame.install();
  frame.focus(frame.password);
  assert.deepEqual(frame.events, []);
  assert.equal(frame.window.clearDownloadLoginReady, undefined);
  for (const hide of [
    document => { document.hidden = true; },
    document => { document.hasFocus = () => false; },
  ]) {
    const p = page();
    p.install();
    p.focus(p.password);
    hide(p.document);
    p.ready();
    assert.deepEqual(p.events, []);
  }
});

test('new-password, ambiguous and different-origin forms stay closed', () => {
  for (const configure of [
    field => { field.autocomplete = 'new-password'; },
    field => { field.form.elements.push(new field.constructor('password')); },
    field => { field.form.getAttribute = () => 'https://other.invalid'; },
  ]) {
    const p = page();
    configure(p.password);
    p.install();
    p.ready();
    p.focus(p.username);
    p.focus(p.password);
    assert.deepEqual(p.events, []);
  }
});
