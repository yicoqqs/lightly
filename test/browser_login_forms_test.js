// Run with node --test test/browser_login_forms_test.js. Only the in-memory
// input elements below are used. No browser, website or credential store.
const assert = require('node:assert/strict');
const {EventEmitter} = require('node:events');
const {readFileSync} = require('node:fs');
const {join} = require('node:path');
const {test} = require('node:test');
const {runInNewContext} = require('node:vm');

// Exercise the exact JS assembled by the Windows runner.
const source = file => readFileSync(join(__dirname, '../windows/runner', file), 'utf8');
const [, fields] = source('browser_login_fields.h').match(
  /kFindLoginUsername\[\]\s*=\s*R"JS\(([\s\S]*?)\)JS";/);
const [, start, end] = source('browser_passwords.cpp').match(
  /kFillLoginScript\s*=\s*std::string\(R"JS\(([\s\S]*?)\)JS"\)\s*\+\s*kFindLoginUsername\s*\+\s*R"JS\(([\s\S]*?)\)JS";/);
const script = start + fields + end;

class Events extends EventEmitter {
  addEventListener(type, fn) { this.on(type, fn); }
  removeEventListener(type, fn) { this.off(type, fn); }
}

function fixture() {
  const location = new URL('https://example.invalid/login');
  const login = {origin: location.origin, username: 'fixture', password: 'stub'};
  const window = new Events();
  window.location = location;
  window.top = window;
  const document = new Events();
  const page = {window, document, events: [], elapsed: 0};

  class HTMLInputElement {
    constructor(form, type) {
      this.form = form;
      this.type = type;
      this.name = type === 'text' ? 'username' : 'password';
      this.autocomplete = '';
      this.isConnected = true;
      this.value = '';
    }
    get value() { return this.text; }
    set value(text) { this.text = text; }
    getAttribute(name) { return this[name] ?? null; }
    getClientRects() { return [{}]; }
    getRootNode() { return document; }
    matches(selector) { return selector === ':disabled' && this.disabled; }
    compareDocumentPosition(field) {
      const inputs = page.form.elements;
      return inputs.indexOf(field) > inputs.indexOf(this) ? 4 : 2;
    }
    dispatchEvent(event) {
      page.events.push(this.type + '.' + event.type);
      if (event.bubbles) document.emit(event.type, {target: this, isTrusted: false});
      if (event.type === 'input') page.onInput?.(this);
      return true;
    }
  }

  page.newForm = () => {
    if (page.form) {
      page.form.isConnected = false;
      for (const input of page.form.elements) input.isConnected = false;
    }
    const form = page.form = {
      isConnected: true,
      getAttribute(name) { return this[name] ?? null; },
    };
    page.username = new HTMLInputElement(form, 'text');
    page.password = new HTMLInputElement(form, 'password');
    form.elements = [page.username, page.password];
    document.activeElement = page.username;
  };
  page.replacePassword = () => {
    page.password.isConnected = false;
    if (document.activeElement === page.password) document.activeElement = null;
    page.form.elements[1] = page.password = new HTMLInputElement(page.form, 'password');
  };
  page.newForm();
  Object.defineProperty(document, 'URL', {get: () => location.href});
  document.baseURI = location.href;
  document.hidden = false;
  document.querySelectorAll = selector => {
    if (selector === 'input') return page.form.elements;
    assert.match(selector, /^input\[type=['"]?password['"]?\]$/);
    return page.form.elements.filter(input => input.type === 'password');
  };
  let timers = 0;
  const fill = runInNewContext(script, {
    document, window, location, HTMLInputElement, URL, Event,
    Node: {DOCUMENT_POSITION_FOLLOWING: 4},
    performance: {now: () => page.elapsed},
    getComputedStyle: () => ({visibility: 'visible'}),
    // Let microtasks from simulated page renders finish before each retry.
    setTimeout(fn, delay) {
      assert.ok(++timers <= 20, 'unbounded retry');
      return setImmediate(() => {
        page.elapsed += delay;
        fn();
      });
    },
    clearTimeout: clearImmediate,
  });
  page.fill = async () => {
    const result = await fill(login);
    assert.equal(document.eventNames().length, 0, 'document listeners left behind');
    assert.equal(window.eventNames().length, 0, 'window listeners left behind');
    return result;
  };
  page.filled = () => page.username.value === login.username &&
    page.password.value === login.password;
  page.inputs = () => page.events.filter(event => event === 'password.input').length;
  return page;
}

test('stable fields receive a single pair of notifications each', async () => {
  const page = fixture();
  page.document.activeElement = page.password;
  assert.equal(await page.fill(), true);
  assert.ok(page.filled());
  assert.deepEqual(page.events, ['text.input', 'text.change', 'password.input', 'password.change']);
});

for (const trigger of ['username', 'password']) {
  test('same form rebuilds its password box on ' + trigger + ' input', async () => {
    const page = fixture();
    page.onInput = field => {
      if (field !== page[trigger]) return;
      page.onInput = null;
      page.replacePassword();
    };
    assert.equal(await page.fill(), true);
    assert.ok(page.filled());
  });
}

test('a deferred clear after the first input is retried', async () => {
  const page = fixture();
  page.onInput = field => {
    if (field === page.password && page.inputs() === 1) {
      queueMicrotask(() => { field.value = ''; });
    }
  };
  assert.equal(await page.fill(), true);
  assert.ok(page.filled());
  assert.equal(page.inputs(), 2);
});

test('a temporary gap before the same form renders its new field is tolerated', async () => {
  const page = fixture();
  page.onInput = field => {
    if (field !== page.username) return;
    page.password.isConnected = false;
    page.form.elements.pop();
    queueMicrotask(page.replacePassword);
  };
  assert.equal(await page.fill(), true);
  assert.ok(page.filled());
  assert.equal(page.inputs(), 1);
});

test('a replacement field must still be a login field', async () => {
  const page = fixture();
  page.onInput = field => {
    if (field !== page.username) return;
    page.replacePassword();
    page.password.autocomplete = 'new-password';
  };
  assert.equal(await page.fill(), false);
  assert.equal(page.inputs(), 0);
});

test('a formless page can only fill the originally selected field', async () => {
  const page = fixture();
  page.username.form = page.password.form = null;
  page.onInput = field => {
    if (field !== page.password) return;
    page.replacePassword();
    page.password.form = null;
  };
  assert.equal(await page.fill(), false);
  assert.equal(page.inputs(), 1);
  assert.ok(!page.password.value);
});

test('a page that always clears the field eventually reports failure', async () => {
  const page = fixture();
  page.onInput = field => {
    if (field === page.password) queueMicrotask(() => { field.value = ''; });
  };
  assert.equal(await page.fill(), false);
  assert.equal(page.inputs(), 3);
});

for (const [scenario, change] of Object.entries({
  'another origin': p => { p.window.location.href = 'https://other.invalid/'; },
  'a subframe': p => { p.window.top = {}; },
  'a different form origin': p => { p.form.action = 'https://other.invalid/'; },
  'a new password': p => { p.password.autocomplete = 'new-password'; },
  'an ambiguous form': p => {
    p.form.elements.push(new p.password.constructor(p.form, 'password'));
  },
})) {
  test('rejects ' + scenario + ' before editing', async () => {
    const page = fixture();
    change(page);
    assert.equal(await page.fill(), false);
    assert.deepEqual(page.events, []);
  });
}

const cancellations = {
  'the tab was hidden and shown again': p => { p.document.emit('visibilitychange'); },
  'the page is unloaded': p => { p.window.emit('pagehide'); },
  'the window loses focus': p => { p.window.emit('blur'); },
  'a user submits immediately': p => { p.document.emit('submit', {isTrusted: true}); },
  'a user presses Enter': p => { p.document.emit('keydown', {key: 'Enter', isTrusted: true}); },
  'a user clears the field': p => {
    p.document.emit('input', {target: p.password, isTrusted: true});
  },
  'a user starts editing': p => {
    p.document.emit('beforeinput', {target: p.username, isTrusted: true});
  },
  'a user clicks elsewhere': p => {
    p.document.emit('pointerdown', {isTrusted: true});
  },
};

for (const [scenario, interrupt] of Object.entries({
  ...cancellations,
  'the page URL changes': p => { p.window.location.pathname = '/other'; },
  'the tab is hidden': p => { p.document.hidden = true; },
  'the retry deadline elapsed': p => { p.elapsed += 1000; },
  'the entire form is replaced': p => { p.newForm(); },
  'the form action becomes cross-origin': p => { p.form.action = 'https://other.invalid/'; },
  'the page supplies a different nonempty value': p => { p.password.value = 'other'; },
})) {
  test('stops retrying when ' + scenario, async () => {
    const page = fixture();
    page.onInput = field => {
      if (field !== page.password) return;
      queueMicrotask(() => {
        field.value = '';
        interrupt(page);
      });
    };
    assert.equal(await page.fill(), scenario in cancellations ? null : false);
    assert.equal(page.inputs(), 1);
    assert.equal(page.filled(), false);
  });
}
