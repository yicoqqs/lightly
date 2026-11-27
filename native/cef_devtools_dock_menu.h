#ifndef LIGHTLY_CEF_DEVTOOLS_DOCK_MENU_H_
#define LIGHTLY_CEF_DEVTOOLS_DOCK_MENU_H_

inline constexpr char kDevToolsFrontendPrefix[] = "devtools://devtools/bundled/";
inline constexpr char kDevToolsDockBinding[] = "clearDownloadDevToolsDock";

// Loaded only in the embedded DevTools frontend to extend its main menu.
inline constexpr char kDevToolsDockMenu[] = R"JS(
(async () => {
  if (location.protocol !== 'devtools:' || location.hostname !== 'devtools' ||
      !location.pathname.startsWith('/bundled/') || window !== window.top) return;
  if (globalThis.clearDownloadDockMenuInstalled) return;
  const send = globalThis.clearDownloadDevToolsDock;
  if (typeof send !== 'function') return;
  const {ContextMenu} =
      await import('devtools://devtools/bundled/ui/legacy/legacy.js');
  const prototype = ContextMenu.ContextMenu.prototype;
  const show = prototype.show;
  if (typeof show !== 'function' || typeof prototype.headerSection !== 'function') return;
  if (globalThis.clearDownloadDockMenuInstalled) return;

  function isMainMenu(event) {
    if (event?.composedPath().some(node => node.classList?.contains('main-menu'))) {
      return true;
    }
    let element = event?.target;
    while (element instanceof Element) {
      if (element.classList.contains('main-menu')) return true;
      element = element.parentElement ?? element.getRootNode().host;
    }
    return false;
  }

  function dockRow(menu) {
    const row = document.createElement('div');
    row.className = 'flex-auto flex-centered location-menu';
    row.tabIndex = -1;
    row.setAttribute('aria-label', '\u505c\u9760\u4fa7');
    const title = document.createElement('span');
    title.className = 'dockside-title';
    title.textContent = '\u505c\u9760\u4fa7';
    row.append(title);
    const toolbar = document.createElement('div');
    toolbar.style.cssText =
        'display:flex;flex-shrink:0;align-items:center;gap:1px;margin-left:auto';
    toolbar.addEventListener('mousedown', event => event.stopPropagation());
    row.append(toolbar);
    const choices = [
      ['window', '\u72ec\u7acb\u7a97\u53e3'],
      ['left', '\u505c\u9760\u5de6\u4fa7'],
      ['bottom', '\u505c\u9760\u5e95\u90e8'],
      ['right', '\u505c\u9760\u53f3\u4fa7'],
    ];
    const buttons = choices.map(([dock, label]) => {
      const button = document.createElement('button');
      const selected = dock === globalThis.clearDownloadDockSide;
      button.type = 'button';
      button.title = label;
      button.setAttribute('aria-label', label);
      button.setAttribute('aria-pressed', String(selected));
      button.style.cssText = 'display:grid;place-items:center;box-sizing:border-box;' +
          'width:25px;height:24px;padding:0;border:0;border-radius:4px;cursor:pointer;' +
          (selected ? 'color:var(--sys-color-primary,#175cd3);' +
              'background:var(--sys-color-tonal-container,#e8f0fe)' :
              'color:var(--sys-color-on-surface,#30343b);background:transparent');
      const icon = document.createElementNS('http://www.w3.org/2000/svg', 'svg');
      icon.setAttribute('viewBox', '0 0 16 16');
      icon.setAttribute('width', '16');
      icon.setAttribute('height', '16');
      icon.setAttribute('aria-hidden', 'true');
      const glyph = document.createElementNS('http://www.w3.org/2000/svg', 'path');
      const outline = 'M2.5 3.5h11v9h-11z';
      glyph.setAttribute('d', {
        window: 'M5 2.5h8.5V11H5z M3 5v8h8',
        left: outline + ' M6 3.5v9',
        bottom: outline + ' M2.5 9h11',
        right: outline + ' M10 3.5v9',
      }[dock]);
      glyph.setAttribute('fill', 'none');
      glyph.setAttribute('stroke', 'currentColor');
      glyph.setAttribute('stroke-width', '1.3');
      glyph.setAttribute('stroke-linejoin', 'round');
      icon.append(glyph);
      button.append(icon);
      button.addEventListener('click', event => {
        event.stopPropagation();
        menu.discard();
        send(dock);
      });
      toolbar.append(button);
      return button;
    });
    row.addEventListener('keydown', event => {
      if (event.key !== 'ArrowLeft' && event.key !== 'ArrowRight') return;
      const index = buttons.findIndex(button => button.matches(':focus-within'));
      const next = Math.max(0, Math.min(buttons.length - 1,
          index + (event.key === 'ArrowLeft' ? -1 : 1)));
      buttons[next].focus();
      event.preventDefault();
      event.stopPropagation();
    });
    return row;
  }

  prototype.show = function() {
    if (isMainMenu(this.event)) {
      this.headerSection().appendCustomItem(dockRow(this), 'dock-side');
    }
    return show.call(this);
  };
  globalThis.clearDownloadDockMenuInstalled = true;
  send('ready');

  function findToolbarControls() {
    const buttons = [];
    let menu;
    function collect(root) {
      for (const node of root.querySelectorAll('*')) {
        if (node.classList.contains('main-menu')) menu = node;
        if (node.matches('button, devtools-button')) buttons.push(node);
        if (node.shadowRoot) collect(node.shadowRoot);
      }
    }
    collect(document);
    if (!menu) return {};
    const bounds = menu.getBoundingClientRect();
    const first = buttons.find(button => {
      const item = button.getBoundingClientRect();
      return item.width > 0 && item.width <= 35 && item.left < 38 &&
          Math.abs(item.top + item.height / 2 - bounds.top - bounds.height / 2) < 6;
    });
    return {menu, first};
  }

  function toolbarButton(title, path, command) {
    const button = document.createElement('button');
    button.type = 'button';
    button.title = title;
    button.setAttribute('aria-label', title);
    button.style.cssText = 'display:inline-grid;place-items:center;flex:none;' +
        'width:24px;height:24px;padding:0;border:0;border-radius:4px;' +
        'background:transparent;color:var(--sys-color-on-surface,#333);cursor:pointer';
    const svg = document.createElementNS('http://www.w3.org/2000/svg', 'svg');
    svg.setAttribute('width', '16');
    svg.setAttribute('height', '16');
    svg.setAttribute('viewBox', '0 0 16 16');
    svg.setAttribute('aria-hidden', 'true');
    const glyph = document.createElementNS('http://www.w3.org/2000/svg', 'path');
    glyph.setAttribute('d', path);
    glyph.setAttribute('fill', 'none');
    glyph.setAttribute('stroke', 'currentColor');
    glyph.setAttribute('stroke-width', '1.3');
    glyph.setAttribute('stroke-linejoin', 'round');
    svg.append(glyph);
    button.append(svg);
    button.addEventListener('click', () => send(command));
    return button;
  }

  async function installToolbar() {
    for (let attempt = 0; attempt < 80; attempt++) {
      const {menu, first} = findToolbarControls();
      if (menu && first) {
        const device = toolbarButton('\u5207\u6362\u8bbe\u5907\u5de5\u5177\u680f',
            'M1.5 3h9v8h-9z M5 13h3 M11.5 6H15v7h-3.5z', 'deviceToggle');
        device.slot = first.slot;
        first.after(device);
        const close = toolbarButton('\u5173\u95ed\u5f00\u53d1\u8005\u5de5\u5177',
            'M4 4l8 8 M12 4l-8 8', 'close');
        close.slot = menu.slot;
        menu.after(close);
        globalThis.clearDownloadSyncDeviceToolbar = () => {
          const mode = globalThis.clearDownloadDeviceMode;
          const enabled = mode === 'portrait' || mode === 'landscape';
          device.setAttribute('aria-pressed', String(enabled));
          device.style.backgroundColor = enabled ? 'var(--sys-color-tonal-container,#e8f0fe)' : 'transparent';
          device.style.color = enabled ? 'var(--sys-color-primary,#175cd3)' : 'var(--sys-color-on-surface,#333)';
        };
        globalThis.clearDownloadSyncDeviceToolbar();
        return;
      }
      await new Promise(resolve => setTimeout(resolve, 100));
    }
  }
  await installToolbar();
})().catch(error => console.warn('ClearDownload DevTools dock menu:', error));
)JS";

#endif
