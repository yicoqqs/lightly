(() => {
  const excluded = [
    'script', 'style', 'noscript', 'template', 'pre',
    'input', 'textarea', 'select', 'option', '[contenteditable]:not([contenteditable="false"])',
    'svg', 'canvas', '[hidden]', '[aria-hidden="true"]', '[translate="no"]', '.notranslate',
  ].join(',');
  const han = /\p{Script=Han}/u;
  const sentenceWords = /\b(?:you|your|we|our|it|this|that|there|these|those|is|are|was|were|can|could|will|would|should|must|has|have|do|does|did|not)\b/i;
  const englishCues = /\b(?:the|that|this|those|these|are|was|were|will|would|could|should|must|have|does|your|you|when|before|after|until|unless|with|without|from|into|for|of|if|not|then)\b/gi;
  const languageChrome = 'nav,header,footer,aside,form,button,[role="navigation"],[role="menu"],[role="dialog"],[aria-busy="true"]';
  const instructionStarts = new Set([
    'please', 'click', 'open', 'choose', 'select', 'save', 'restart', 'enter',
    'turn', 'check', 'run', 'press', 'type', 'read', 'keep', 'use', 'close',
    'download', 'install', 'log', 'sign', 'try', 'wait', 'stop', 'continue',
  ]);
  const contextBlocks = new Set([
    'p', 'li', 'dt', 'dd', 'td', 'th', 'div', 'blockquote', 'figcaption', 'summary',
    'h1', 'h2', 'h3', 'h4', 'h5', 'h6',
  ]);
  const inlineAnnotations = new Set([
    'a', 'b', 'strong', 'em', 'i', 'u', 's', 'small', 'mark', 'sub', 'sup', 'abbr', 'span',
  ]);
  const inlineLiterals = new Set(['code', 'kbd', 'samp']);
  const literalTokens = /\bZX\s*8\d+\b/gi;
  const comparisonExcluded = [
    'script', 'style', 'template', 'noscript', 'svg', 'canvas', 'pre', 'input', 'textarea', 'select',
    '[hidden]', '[aria-hidden="true"]', '[contenteditable]:not([contenteditable="false"])',
  ].join(',');
  let page;
  let restored;

  function onScreen(rect) {
    return rect.width > 0 && rect.height > 0 && rect.bottom > 0 &&
      rect.top < innerHeight && rect.right > 0 && rect.left < innerWidth;
  }

  function pageUrl(local) {
    // A fragment can select a tab within the same document.
    return local ? location.href.split('#', 1)[0] : location.href;
  }

  function looksLikeEnglishProse(text, sentenceEnd = false) {
    const words = text.match(/[a-z]+(?:['’][a-z]+)?/gi);
    if (!words) return false;
    const terminal = sentenceEnd || /[.!?]["'’”\)\]]*$/u.test(text);
    const instruction = instructionStarts.has(words[0].toLowerCase());
    if (words.length < 2) return instruction && terminal;
    const sentenceCase = words.slice(1).some(word => /^[a-z]/.test(word));
    if (sentenceWords.test(text) && (terminal || (words.length >= 3 && sentenceCase))) return true;
    if (instruction && (terminal || (words.length >= 3 && sentenceCase))) return true;
    return terminal && words.length >= 5 && sentenceCase;
  }

  function englishRanges(text) {
    const ranges = [];
    // Keep Chinese punctuation and text outside the replacement ranges.
    for (const match of text.matchAll(/[^\p{Script=Han}。！？；：、，〈〉《》「」『』【】（）\r\n]+/gu)) {
      const fragment = match[0].trim().replace(/^[“‘]+|[”’]+$/gu, '').trim();
      const start = match.index + match[0].indexOf(fragment);
      const end = start + fragment.length;
      const following = text.slice(end, match.index + match[0].length + 1);
      if (looksLikeEnglishProse(fragment, /[。！？]$/u.test(following))) ranges.push({start, end});
    }
    return ranges;
  }

  function scanner(local, discovered, root = document.body, unaligned) {
    const styles = new WeakMap();
    const range = document.createRange();
    const walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT);
    let rootText = root.nodeType === Node.TEXT_NODE ? root : undefined;
    const letters = local ? /[a-z]{2}/i : /\p{L}/u;

    function classify(element) {
      const parents = [];
      let result;
      for (let ancestor = element; ancestor; ancestor = ancestor.parentElement) {
        result = styles.get(ancestor);
        if (result) break;
        parents.push(ancestor);
      }
      for (let index = parents.length - 1; index >= 0; index--) {
        const parent = parents[index];
        const style = getComputedStyle(parent);
        const insideCollapsedDetails = result?.closedSummary !== undefined &&
          result.closedSummary !== parent;
        const blocked = result?.excluded || insideCollapsedDetails || parent.matches(excluded) ||
          style.display === 'none' || style.opacity === '0' || style.contentVisibility === 'hidden';
        const literal = inlineLiterals.has(parent.localName);
        const inline = style.display === 'inline' || style.display === 'contents';
        result = {
          excluded: blocked || literal,
          literal: literal && !blocked && (inline || style.display === 'inline-block'),
          visible: style.visibility === 'visible',
          inline,
          closedSummary: parent.localName === 'details' && !parent.open
            ? parent.querySelector(':scope > summary') : undefined,
        };
        styles.set(parent, result);
      }
      return result;
    }

    function chineseSibling(node, direction) {
      for (let sibling = node[direction], checked = 0; sibling && checked < 3;
          sibling = sibling[direction], checked++) {
        let nearby;
        if (sibling.nodeType === Node.TEXT_NODE) {
          nearby = sibling.data;
        } else if (sibling.nodeType === Node.ELEMENT_NODE) {
          const style = classify(sibling);
          if (!style.inline) break;
          if (style.excluded || !style.visible) continue;
          nearby = sibling.textContent;
        } else continue;
        if (han.test(direction === 'previousSibling' ? nearby.slice(-120) : nearby.slice(0, 120))) return true;
      }
      return false;
    }

    function hasChineseContext(node) {
      for (let current = node, depth = 0; current.parentElement && depth < 5; depth++) {
        if (chineseSibling(current, 'previousSibling') || chineseSibling(current, 'nextSibling')) {
          return !node.parentElement.closest('nav,button,[role="button"],[role="tab"],[role="menuitem"]');
        }
        if (!classify(current.parentElement).inline) break;
        current = current.parentElement;
      }
      return false;
    }

    function describeContext(node) {
      let block = node.parentElement;
      for (let depth = 0; depth < 3 && inlineAnnotations.has(block?.localName); depth++) {
        block = block.parentElement;
      }
      if (!contextBlocks.has(block?.localName) || !block.children.length ||
          block.childNodes.length > 18 || unaligned.has(block) || !root.contains(block)) return null;

      const originals = new Map();
      const anchors = [];
      const literals = [];
      let characters = 0;
      function captureLayout(element, depth) {
        const children = [...element.childNodes];
        const gaps = [[]];
        const annotations = [];
        const source = [];
        for (const child of children) {
          if (child.nodeType === Node.TEXT_NODE) {
            characters += child.data.length;
            if (characters > 1024) return null;
            originals.set(child, child.data);
            gaps.at(-1).push(child);
            source.push(child.data);
            continue;
          }
          if (child.nodeType !== Node.ELEMENT_NODE || depth === 3 ||
              anchors.length + literals.length >= 8 || child.childNodes.length > 8 ||
              child.isContentEditable) return null;
          if (!inlineAnnotations.has(child.localName) && !inlineLiterals.has(child.localName)) return null;
          const style = classify(child);
          if (!style.visible) return null;
          if (style.literal) {
            const original = child.textContent;
            if (!original.trim() || original.length > 160) return null;
            const token = `ZX8${literals.length + 1}`;
            literals.push(token);
            annotations.push({element: child, token, original});
            source.push(` ${token} `);
          } else {
            if (style.excluded || !style.inline) return null;
            const anchorIndex = anchors.length;
            anchors.push('');
            const layout = captureLayout(child, depth + 1);
            if (!layout || !/[a-z]/i.test(layout.source)) return null;
            anchors[anchorIndex] = layout.source.trim();
            annotations.push({...layout, anchorIndex});
            source.push(layout.source);
          }
          gaps.push([]);
        }
        let edgeHint;
        if (depth && annotations.length === 1 && !annotations[0].token &&
            anchors.length + literals.length < 8) {
          const [left, right] = gaps.map(gap => gap.map(node => node.data).join('').trim());
          const hint = left && !right ? left : !left && right ? right : '';
          if (hint.length <= 96 && /[a-z]+\s+[a-z]+/i.test(hint)) {
            edgeHint = anchors.length;
            anchors.push(hint);
          }
        }
        return {element, children, gaps, annotations, edgeHint, source: source.join('')};
      }
      const layout = captureLayout(block, 0);
      if (!layout || !originals.has(node) || !layout.annotations.length) return null;
      const full = block.textContent;
      const original = full.trim();
      const text = layout.source.trim();
      const prose = literals.length ? text.replace(literalTokens, '') : text;
      // Ignore paragraphs already containing names indistinguishable from a placeholder.
      if (literals.length && full.match(literalTokens)) return null;
      if (original.length < (literals.length ? 12 : 24) || original.length > 720 ||
          text.length > 720 || han.test(prose) || !looksLikeEnglishProse(prose)) return null;
      for (const [part, original] of originals) {
        const previous = discovered.get(part);
        if (previous && (original === previous.translated ||
            (original === previous.original && previous.translated === undefined))) return null;
      }
      const start = full.indexOf(original);
      return {node, original: node.data, parent: block, text, visible: onScreen(block.getBoundingClientRect()),
        context: {block, layout, originals, anchors, literals,
          leading: full.slice(0, start), trailing: full.slice(start + original.length)}};
    }

    function describe(node) {
      const original = node.data;
      const previous = discovered?.get(node);
      if (previous && (original === previous.translated ||
          (original === previous.original && previous.translated === undefined))) return null;
      const text = original.trim();
      const parent = node.parentElement;
      if (!parent || !letters.test(text)) return null;
      const style = classify(parent);
      if (style.excluded || style.closedSummary !== undefined || !style.visible || parent.isContentEditable) return null;
      let ranges;
      if (local && han.test(text)) {
        ranges = englishRanges(text);
        if (!ranges.length) return null;
      } else if (local && text.length <= 160 && hasChineseContext(node) && !looksLikeEnglishProse(text)) {
        return null;
      }
      if (unaligned && !ranges) {
        const contextual = describeContext(node);
        if (contextual) return contextual;
      }
      range.selectNodeContents(node);
      let hasBounds = false;
      let visible = false;
      for (const rect of range.getClientRects()) {
        if (!rect.width || !rect.height) continue;
        hasBounds = true;
        visible = local && onScreen(rect);
        if (visible || !local) break;
      }
      return hasBounds ? {node, parent, original, text, start: original.indexOf(text), visible, ranges,
        previous: previous?.original === original ? previous.translated : undefined} : null;
    }

    function scan(accept, budget = Infinity) {
      const startTime = performance.now();
      let seen = 0;
      for (let node; (node = rootText ?? walker.nextNode());) {
        rootText = undefined;
        const item = describe(node);
        if (item && !accept(item)) return false;
        if (budget !== Infinity && (++seen >= 128 ||
            (seen % 16 === 0 && performance.now() - startTime >= budget))) return false;
      }
      return true;
    }

    function seedViewport(accept) {
      const startTime = performance.now();
      for (const y of [0.18, 0.34, 0.5, 0.66, 0.82, 0.08]) {
        for (const x of [0.15, 0.35, 0.58, 0.8]) {
          if (performance.now() - startTime >= 7) return;
          const node = document.caretPositionFromPoint(innerWidth * x, innerHeight * y)?.offsetNode;
          if (node?.nodeType !== Node.TEXT_NODE || !document.body?.contains(node)) continue;
          const item = describe(node);
          if (!item?.visible) continue;
          accept(item);
        }
      }
    }

    function sampleLanguage() {
      const walker = document.createTreeWalker(root, NodeFilter.SHOW_ELEMENT | NodeFilter.SHOW_TEXT, {
        acceptNode(node) {
          if (node.nodeType === Node.ELEMENT_NODE &&
              (node.matches(languageChrome) || classify(node).excluded)) return NodeFilter.FILTER_REJECT;
          return NodeFilter.FILTER_ACCEPT;
        },
      });
      if (root.matches(languageChrome) || classify(root).excluded) return null;
      let sample = '';
      for (let i = 0, node; i < 200 && sample.length < 1400 && (node = walker.nextNode()); i++) {
        if (node.nodeType !== Node.TEXT_NODE) continue;
        if (!classify(node.parentElement).visible) continue;
        const fragment = node.data.slice(0, 320).trim();
        if (fragment) sample += ' ' + fragment;
      }
      const latin = sample.match(/\b[a-z]+(?:['’][a-z]+)?\b/gi)?.length ?? 0;
      const cues = sample.match(englishCues)?.length ?? 0;
      const other = sample.replace(/[a-z]/gi, '').match(/\p{L}/gu)?.length ?? 0;
      if (latin >= 8 && cues >= 2 && cues * 8 >= latin && latin >= other) return 'english';
      if (document.readyState === 'loading') return null;
      if (other >= 16 || (latin >= 28 && cues * 8 < latin)) return 'other';
      return null;
    }

    return {scan, seedViewport, sampleLanguage};
  }

  function clearDiscovery(item, discovered) {
    if (item.context) {
      for (const node of item.context.originals.keys()) {
        if (discovered.get(node)?.context === item.context) discovered.delete(node);
      }
    } else if (discovered.get(item.node) === item) discovered.delete(item.node);
  }

  function sameChildren(parent, children) {
    return parent.childNodes.length === children.length &&
      children.every((child, index) => parent.childNodes[index] === child);
  }

  function matchesContextEdit(element, edit) {
    if (!sameChildren(element, edit.after)) return false;
    for (const [node, value] of edit.afterText) {
      if (node.data !== value) return false;
    }
    return true;
  }

  function paragraphText(job, block, original) {
    const stack = [block];
    const parts = [];
    let visited = 0;
    let length = 0;
    let includesTranslation = false;
    while (stack.length) {
      if (++visited > 320) return null;
      const node = stack.pop();
      if (node.nodeType === Node.TEXT_NODE) {
        const write = job.writes.get(node);
        const matches = write && node.data === write.translated;
        const text = original && matches ? write.original : node.data;
        length += text.length;
        if (length > 6000) return null;
        includesTranslation ||= !!matches;
        parts.push(text);
      } else if (node.nodeType === Node.ELEMENT_NODE) {
        if (node.matches(comparisonExcluded) ||
            (node !== block && contextBlocks.has(node.localName))) continue;
        const style = getComputedStyle(node);
        if (style.display === 'none' || style.visibility !== 'visible' ||
            style.opacity === '0' || style.contentVisibility === 'hidden') continue;
        if (node.localName === 'br') {
          parts.push('\n');
          continue;
        }
        const edit = original ? job.contextEdits.get(node) : undefined;
        if (edit && !matchesContextEdit(node, edit)) return null;
        const children = edit?.before ?? node.childNodes;
        if (stack.length + children.length > 320) return null;
        for (let index = children.length - 1; index >= 0; index--) stack.push(children[index]);
      }
    }
    return includesTranslation ? parts.join('').trim() : null;
  }

  function orderChildren(parent, children) {
    let cursor = parent.firstChild;
    for (const child of children) {
      if (child === cursor) cursor = cursor.nextSibling;
      else parent.insertBefore(child, cursor);
    }
  }

  function locatePhrase(translation, value) {
    if (typeof value !== 'string') return null;
    const exact = value.trim();
    const phrase = exact.replace(/^[“‘"]+|[”’"]+$/gu, '').replace(/[。.!！？?]+$/u, '');
    // An isolated phrase can acquire a subject or determiner absent from the full sentence.
    const shorter = phrase.replace(/^(?:您|你|该|此|这个|那个|这些|那些|请)\s*/u, '');
    const candidates = [exact, phrase];
    if (/\p{Script=Han}.*\p{Script=Han}/u.test(shorter)) candidates.push(shorter);
    for (const candidate of candidates) {
      if (!candidate) continue;
      const start = translation.indexOf(candidate);
      if (start >= 0 && translation.indexOf(candidate, start + 1) < 0) {
        return {start, end: start + candidate.length};
      }
    }
    return null;
  }

  function locateAnnotations(translation, anchors, annotations) {
    const matches = [];
    for (const annotation of annotations) {
      const match = locatePhrase(translation, annotation.token ?? anchors[annotation.anchorIndex]);
      if (!match) return null;
      matches.push({...match, annotation});
    }
    matches.sort((a, b) => a.start - b.start);
    return matches.some((match, index) => index && match.start < matches[index - 1].end)
      ? null : matches;
  }

  function locateNestedEdge(layout, translation, anchors) {
    if (layout.edgeHint === undefined) return null;
    const hint = locatePhrase(translation, anchors[layout.edgeHint]);
    if (!hint) return null;
    const before = translation.slice(0, hint.start);
    const after = translation.slice(hint.end);
    const substantive = /[\p{L}\p{N}]/u;
    if (substantive.test(before) === substantive.test(after)) return null;
    // A uniquely located unmarked phrase at the edge leaves one span for the nested element.
    const trimmed = (substantive.test(before) ? before : after)
      .replace(/^[\s\p{P}]+|[\s\p{P}]+$/gu, '');
    if (!han.test(trimmed)) return null;
    const start = substantive.test(before) ? before.indexOf(trimmed) : hint.end + after.indexOf(trimmed);
    return [{annotation: layout.annotations[0], start, end: start + trimmed.length}];
  }

  function fallbackContext(job, item) {
    clearDiscovery(item, job.discovered);
    const {block} = item.context;
    job.unaligned.add(block);
    if (document.body?.contains(block)) job.changeRoots.add(block);
  }

  function resolveLayout(layout, translation, anchors) {
    if (layout.token) {
      return layout.element.textContent === layout.original ? {layout} : null;
    }
    if (!sameChildren(layout.element, layout.children)) return null;
    const matched = locateAnnotations(translation, anchors, layout.annotations) ??
      locateNestedEdge(layout, translation, anchors);
    if (!matched) return null;
    const parts = [];
    let offset = 0;
    for (const match of matched) {
      const child = resolveLayout(match.annotation, translation.slice(match.start, match.end), anchors);
      if (!child) return null;
      parts.push({value: translation.slice(offset, match.start), child});
      offset = match.end;
    }
    parts.push({value: translation.slice(offset)});
    return {layout, parts};
  }

  function applyContext(job, item, translation, anchors = []) {
    const {block, layout, originals, literals, leading, trailing} = item.context;
    const plan = typeof translation === 'string' && Array.isArray(anchors) &&
      anchors.length === item.context.anchors.length && document.body?.contains(block) &&
      (!literals.length || preservesLiterals(translation, literals)) &&
      resolveLayout(layout, translation, anchors);
    if (!plan || [...originals].some(([node, original]) => node.data !== original)) {
      fallbackContext(job, item);
      return 0;
    }

    plan.parts[0].value = leading + plan.parts[0].value;
    plan.parts.at(-1).value += trailing;
    const afterText = new Map();
    const edits = [];
    let changed = 0;
    function writeText(nodes, value) {
      for (const [index, node] of nodes.entries()) {
        const original = node.data;
        const translated = index === 0 ? value : '';
        const record = {node, original, translated};
        job.discovered.set(node, record);
        afterText.set(node, translated);
        if (original !== translated) {
          job.writes.set(node, record);
          node.data = translated;
          changed++;
        }
      }
    }

    function writeLayout({layout, parts}) {
      const nextChildren = [];
      for (const [index, {value, child}] of parts.entries()) {
        const gap = layout.gaps[index];
        if (gap.length) {
          writeText(gap, value);
          nextChildren.push(...gap);
        } else if (value) {
          const node = document.createTextNode(value);
          const record = {node, original: '', translated: value, inserted: true};
          job.discovered.set(node, record);
          job.writes.set(node, record);
          afterText.set(node, value);
          nextChildren.push(node);
          changed++;
        }
        if (child) {
          if (!child.layout.token) writeLayout(child);
          nextChildren.push(child.layout.element);
        }
      }
      if (!sameChildren(layout.element, nextChildren)) {
        edits.push({element: layout.element, before: layout.children, after: nextChildren});
        orderChildren(layout.element, nextChildren);
        changed++;
      }
    }
    writeLayout(plan);
    if (edits.length) job.unaligned.add(block);
    for (const {element, before, after} of edits) {
      job.contextEdits.set(element, {before, after, afterText});
    }
    return changed;
  }

  function preservesLiterals(translation, literals) {
    const remaining = new Set(literals);
    for (const [token] of translation.matchAll(literalTokens)) {
      if (!remaining.delete(token)) return false;
    }
    return remaining.size === 0;
  }

  function schedule(nodes, restoredNodes, discovered) {
    const pending = new Set();
    const visible = new Set();
    const groups = new Map();
    const translations = new Map();
    const splitTexts = new Map();
    const range = document.createRange();
    const maxTextLength = 1100;
    const maxCachedCharacters = 524288;
    let cacheSize = 0;

    function updateViewport(entries) {
      for (const {target, isIntersecting} of entries) {
        for (const index of groups.get(target) ?? []) {
          if (isIntersecting && pending.has(index)) visible.add(index);
          else visible.delete(index);
        }
      }
    }

    const observer = new IntersectionObserver(updateViewport);

    function remove(index) {
      pending.delete(index);
      visible.delete(index);
      splitTexts.delete(index);
      const {parent} = nodes[index];
      const group = groups.get(parent);
      group.delete(index);
      if (!group.size) {
        observer.unobserve(parent);
        groups.delete(parent);
      }
    }

    function nextPart(index, text, ranges) {
      let split = splitTexts.get(index);
      if (!split) {
        const sections = ranges ?? [{start: 0, end: text.length}];
        split = {sections, sectionIndex: 0, remaining: text.slice(sections[0].start, sections[0].end),
          translated: [text.slice(0, sections[0].start)]};
        splitTexts.set(index, split);
      }
      const {remaining} = split;
      let end = remaining.length;
      if (end > maxTextLength) {
        const space = remaining.slice(0, maxTextLength).search(/\s\S*$/u);
        end = space >= maxTextLength / 2 ? space : maxTextLength;
        const last = remaining.charCodeAt(end - 1);
        if (last >= 0xd800 && last <= 0xdbff) end--;
      }
      split.remaining = remaining.slice(end).trimStart();
      return remaining.slice(0, end);
    }

    return {
      get hasPending() {
        return pending.size > 0;
      },

      complete(entries) {
        const complete = [];
        for (const entry of entries) {
          const [index, translated] = entry;
          const split = splitTexts.get(index);
          if (!split) {
            complete.push(entry);
            continue;
          }
          split.translated.push(translated);
          const {text} = nodes[index];
          const section = split.sections[split.sectionIndex];
          if (!split.remaining) {
            const next = split.sections[++split.sectionIndex];
            if (next) {
              split.translated.push(text.slice(section.end, next.start));
              split.remaining = text.slice(next.start, next.end);
            } else {
              split.translated.push(text.slice(section.end));
            }
          }
          if (split.remaining) {
            // Let other pending text go before the rest of an offscreen paragraph.
            pending.delete(index);
            pending.add(index);
          } else {
            complete.push([index, split.translated.join('')]);
            remove(index);
          }
        }
        return complete;
      },

      remember(entries) {
        for (const [index, translated] of entries) {
          const item = nodes[index];
          if (item?.context) continue;
          const text = item?.text;
          if (text === undefined || translations.has(text)) continue;
          const size = text.length + translated.length;
          if (size > maxCachedCharacters) continue;
          translations.set(text, translated);
          cacheSize += size;
        }
        while (translations.size > 512 || cacheSize > maxCachedCharacters) {
          const [text, translated] = translations.entries().next().value;
          cacheSize -= text.length + translated.length;
          translations.delete(text);
        }
      },

      add(index) {
        const {parent, visible: initiallyVisible} = nodes[index];
        pending.add(index);
        if (initiallyVisible) visible.add(index);
        if (!groups.has(parent)) {
          groups.set(parent, new Set());
          observer.observe(parent);
        }
        groups.get(parent).add(index);
      },

      next(first, done) {
        updateViewport(observer.takeRecords());
        const batch = [];
        const reused = [];
        const maxReusedItems = 96;
        const maxReusedCharacters = 24000;
        let length = 0;
        let reusedCharacters = 0;
        const reuseFull = () =>
          reused.length >= maxReusedItems || reusedCharacters >= maxReusedCharacters;

        function fill(indices, onlyVisible) {
          const maxItems = first ? 4 : onlyVisible ? 8 : 12;
          const maxCharacters = first ? 420 : onlyVisible ? 720 : maxTextLength;
          for (const index of indices) {
            const item = nodes[index];
            const {node, original, text, start, context} = item;
            if (!node.isConnected || (!context && node.data !== original)) {
              clearDiscovery(item, discovered);
              remove(index);
              continue;
            }
            if (onlyVisible) {
              range.selectNodeContents(context?.block ?? node);
              let inViewport = false;
              for (const rect of range.getClientRects()) {
                if (onScreen(rect)) {
                  inViewport = true;
                  break;
                }
              }
              if (!inViewport) continue;
            }
            if (context) {
              const {anchors} = context;
              const size = text.length + anchors.reduce((sum, anchor) => sum + anchor.length, 0);
              if (batch.length && length + size > maxCharacters) break;
              batch.push(anchors.length ? [index, text, anchors] : [index, text]);
              length += size;
              remove(index);
              if (batch.length === maxItems || reuseFull()) break;
              continue;
            }
            const previous = restoredNodes?.get(node);
            let cached = translations.get(text);
            const earlier = item.previous ?? (previous?.original === original ? previous.translated : undefined);
            if (earlier !== undefined) {
              const end = earlier.length - (original.length - start - text.length);
              cached = earlier.slice(start, end);
            }
            if (cached !== undefined) {
              if (reused.length && reusedCharacters + cached.length > maxReusedCharacters) break;
              reused.push([index, cached]);
              reusedCharacters += cached.length;
            } else {
              const firstRange = item.ranges?.[0];
              const remaining = splitTexts.get(index)?.remaining;
              const size = remaining?.length ?? (firstRange ? firstRange.end - firstRange.start : text.length);
              if (batch.length && length + size > maxCharacters) break;
              if (firstRange || text.length > maxTextLength) {
                const part = nextPart(index, text, item.ranges);
                batch.push([index, part]);
                length += part.length;
                if (!firstRange || batch.length === maxItems || reuseFull()) break;
                continue;
              }
              batch.push([index, text]);
              length += text.length;
            }
            remove(index);
            if (batch.length === maxItems || reuseFull()) break;
          }
        }

        // Once a paragraph has started, newly visible text gets a turn between its parts.
        const visibleOrder = [...visible].sort((a, b) =>
          Number(splitTexts.has(a)) - Number(splitTexts.has(b)) || a - b);
        fill(visibleOrder, true);
        if (!batch.length && !reuseFull() && (!first || done)) fill(pending, false);
        return {batch, reused};
      },

      finish() {
        observer.disconnect();
      },
    };
  }

  function addScannedNode(job, item) {
    // A single text node must fit in a DevTools response.
    if (item.text.length > 120000) return false;
    if (item.context) {
      for (const [node, original] of item.context.originals) {
        job.discovered.set(node, {original, context: item.context});
      }
    } else job.discovered.set(item.node, item);
    job.nodes.push(item);
    job.scheduler.add(job.nodes.length - 1);
    return true;
  }

  function watchLocal(job) {
    let body = document.body;
    function queue(root) {
      if (root === document.documentElement) root = document.body;
      if (!root || (root.nodeType !== Node.ELEMENT_NODE && root.nodeType !== Node.TEXT_NODE) ||
          !document.body?.contains(root) || job.changeRoots.has(document.body)) return;
      if (job.changeRoots.size >= 64) {
        job.changeRoots.clear();
        root = document.body;
      }
      job.changeRoots.add(root);
      job.changedViewport = true;
      notifyChanges(job);
    }

    job.mutations = new MutationObserver(records => {
      if (page !== job || job.url !== pageUrl(true)) return stopLocal(job);
      if (body !== document.body) {
        body = document.body;
        queue(body);
      }
      for (const record of records) {
        const {target} = record;
        if (record.type === 'characterData') {
          if (job.writes.get(target)?.translated !== target.data) queue(target);
        } else if (record.type === 'attributes') {
          queue(target);
          const controls = target.getAttribute('aria-controls');
          if (controls) {
            for (const id of controls.split(/\s+/)) queue(document.getElementById(id));
          }
        } else {
          const contextual = job.contextEdits.get(target);
          if (contextual && sameChildren(target, contextual.after)) continue;
          for (const node of record.addedNodes) queue(node);
          if (record.removedNodes.length) {
            job.pruneWrites = true;
            if (!record.addedNodes.length) queue(target);
          }
        }
      }
    });
    job.mutations.observe(document, {
      subtree: true, childList: true, characterData: true, attributes: true,
      attributeFilter: ['class', 'style', 'hidden', 'inert', 'open', 'aria-hidden',
        'aria-expanded', 'aria-selected', 'data-state', 'data-active', 'data-open'],
    });
    job.onVisibilityChange = event => {
      if (event.type === 'transitionend' &&
          !['opacity', 'visibility', 'display'].includes(event.propertyName)) return;
      queue(event.type === 'change' ? event.target.parentElement : event.target);
    };
    for (const event of ['change', 'transitionend', 'animationend']) {
      document.addEventListener(event, job.onVisibilityChange, true);
    }
    job.onHashChange = () => queue(document.body);
    window.addEventListener('hashchange', job.onHashChange);
  }

  function hasChangedContent(job) {
    return !!job.changeScan || job.changeRoots.size > 0;
  }

  function notifyChanges(job) {
    if (!job.wake || job.changeNotifyTimer !== undefined) return;
    const delay = Math.max(0, 120 - (performance.now() - job.lastChangeWake));
    job.changeNotifyTimer = setTimeout(() => {
      job.changeNotifyTimer = undefined;
      if (job.wake && hasChangedContent(job)) {
        job.lastChangeWake = performance.now();
        job.wake(true);
      }
    }, delay);
  }

  function scanChanges(job) {
    if (!hasChangedContent(job)) return;
    if (job.changedViewport) {
      job.changedViewport = false;
      if (document.body && typeof document.caretPositionFromPoint === 'function') {
        const {seedViewport} = scanner(true, job.discovered, document.body, job.unaligned);
        seedViewport(item => addScannedNode(job, item));
      }
    }
    if (job.pruneWrites) {
      job.pruneWrites = false;
      for (const node of job.writes.keys()) {
        if (!node.isConnected) job.writes.delete(node);
      }
      for (const block of job.contextEdits.keys()) {
        if (!block.isConnected) job.contextEdits.delete(block);
      }
    }
    const deadline = performance.now() + 7;
    while (performance.now() < deadline) {
      if (!job.changeScan) {
        const root = job.changeRoots.values().next().value;
        if (!root) return;
        job.changeRoots.delete(root);
        if (!document.body?.contains(root)) continue;
        job.changeScan = scanner(true, job.discovered, root, job.unaligned).scan;
      }
      if (!job.changeScan(item => {
        addScannedNode(job, item);
        return true;
      }, deadline - performance.now())) return;
      job.changeScan = undefined;
    }
  }

  function enqueueScan(job) {
    job.scanTimer = setTimeout(() => {
      job.scanTimer = undefined;
      scanLocal(job);
    }, 0);
  }

  function primeViewport(job) {
    job.viewportMoved = false;
    job.lastViewportScan = performance.now();
    job.seedViewport(item => addScannedNode(job, item));
  }

  function stopScanning(job) {
    clearTimeout(job.scanTimer);
    if (job.onScroll) document.removeEventListener('scroll', job.onScroll, true);
    job.onScroll = undefined;
    job.viewportMoved = false;
    job.seedViewport = undefined;
    job.scan = undefined;
  }

  function scanLocal(job) {
    if (page !== job || !job.scheduler) return;
    if (job.url !== pageUrl(true)) return stopLocal(job);
    let visibleItems = 0;
    let visibleCharacters = 0;
    job.done = job.scan(item => {
      if (!addScannedNode(job, item) || !job.first || !item.visible) return true;
      visibleCharacters += item.text.length;
      return ++visibleItems < 4 && visibleCharacters < 420;
    }, 7);
    if (job.done) stopScanning(job);
    else enqueueScan(job);
  }

  function finishRound(job) {
    job.scheduler?.finish();
    stopScanning(job);
    job.scheduler = undefined;
    job.nodes = [];
  }

  function stopLocal(job) {
    finishRound(job);
    job.mutations?.disconnect();
    job.mutations = undefined;
    if (job.onVisibilityChange) {
      for (const event of ['change', 'transitionend', 'animationend']) {
        document.removeEventListener(event, job.onVisibilityChange, true);
      }
      job.onVisibilityChange = undefined;
    }
    if (job.onHashChange) window.removeEventListener('hashchange', job.onHashChange);
    job.onHashChange = undefined;
    job.changeRoots?.clear();
    job.changeScan = undefined;
    clearTimeout(job.changeNotifyTimer);
    job.changeNotifyTimer = undefined;
    job.wake?.(null);
  }

  function localResponse(job, completed = []) {
    // Select visible text before writing translations so geometry reads can reuse the current layout.
    if (job.viewportMoved && performance.now() - job.lastViewportScan >= 64) primeViewport(job);
    scanChanges(job);
    const {batch, reused} = job.scheduler.next(job.first, job.done);
    const changed = applyTranslations(job.token, completed) + applyTranslations(job.token, reused);
    return finishBatch(job, batch, changed);
  }

  function finishBatch(job, batch, changed) {
    const more = !job.done || job.scheduler.hasPending || hasChangedContent(job);
    if (batch.length || changed) job.first = false;
    if (!batch.length && !more) finishRound(job);
    return {changed, batch, more, watching: !!job.mutations};
  }

  function applyTranslations(token, entries) {
    if (page?.token !== token || page.url !== pageUrl(page.local)) return 0;
    let changed = 0;
    for (const [index, translated, anchors] of entries) {
      const item = page.nodes[index];
      if (!item) continue;
      if (item.context) {
        changed += applyContext(page, item, translated, anchors);
        continue;
      }
      const {node, original, text, start} = item;
      if (!node.isConnected || node.data !== original) {
        if (page.discovered?.get(node) === item) page.discovered.delete(node);
        continue;
      }
      if (translated === text) continue;
      item.translated = original.slice(0, start) + translated + original.slice(start + text.length);
      page.writes.set(node, item);
      node.data = item.translated;
      changed++;
    }
    page.applied ||= changed > 0;
    return changed;
  }

  function canCollect() {
    return document.body && ['http:', 'https:'].includes(location.protocol);
  }

  return {
    detectLocalLanguage(expectedUrl) {
      if (expectedUrl !== pageUrl(true) || !canCollect()) return null;
      const root = document.body.querySelector('main,[role="main"]') ?? document.body;
      return scanner(true, undefined, root).sampleLanguage();
    },

    collect(token) {
      if (!canCollect()) return null;
      if (page) this.restore(page.token);
      restored = undefined;
      const nodes = [];
      let length = 0;
      const finished = scanner(false).scan(item => {
        length += item.text.length;
        if (length > 120000 || nodes.length >= 3000) return false;
        nodes.push(item);
        return true;
      });
      if (!finished) return {tooLong: true};
      page = {token, url: location.href, nodes, applied: false, writes: new Map()};
      return {texts: nodes.map(item => item.text)};
    },

    collectLocal(token, expectedUrl = pageUrl(true)) {
      const url = pageUrl(true);
      if (url !== expectedUrl || !['http:', 'https:'].includes(location.protocol)) return null;
      if (page) this.restore(page.token);
      const restoredNodes = restored?.url === url ? restored.nodes : undefined;
      restored = undefined;
      const nodes = [];
      const discovered = new WeakMap();
      const unaligned = new WeakSet();
      const body = document.body;
      const {scan, seedViewport} = body ? scanner(true, discovered, body, unaligned) : {};
      const job = {token, url, nodes, local: true, applied: false,
        first: true, done: !body, scan, discovered, restoredNodes, unaligned,
        writes: new Map(), contextEdits: new Map(),
        changeRoots: new Set(), lastChangeWake: -Infinity,
        scheduler: schedule(nodes, restoredNodes, discovered)};
      page = job;
      job.captureComparisonTarget = event => {
        if (event.isTrusted && job.url === pageUrl(true)) job.comparisonTarget = event.target;
      };
      document.addEventListener('contextmenu', job.captureComparisonTarget, true);
      watchLocal(job);
      if (!body) return localResponse(job);
      if (typeof document.caretPositionFromPoint === 'function') {
        job.seedViewport = seedViewport;
        job.lastViewportScan = -Infinity;
        job.onScroll = () => { job.viewportMoved = true; };
        document.addEventListener('scroll', job.onScroll, {capture: true, passive: true});
        if (scrollY > innerHeight * 2) primeViewport(job);
      }
      if (nodes.length) enqueueScan(job);
      else scanLocal(job);
      return localResponse(job);
    },

    waitLocal(token) {
      const job = page;
      if (job?.token !== token || !job.mutations) return null;
      if (job.url !== pageUrl(true)) {
        stopLocal(job);
        return null;
      }
      job.wake?.(false);
      return new Promise(resolve => {
        const timer = setTimeout(() => finish(false), 8000);
        function finish(result) {
          clearTimeout(timer);
          job.wake = undefined;
          resolve(result);
        }
        job.wake = finish;
        if (hasChangedContent(job)) notifyChanges(job);
      });
    },

    resumeLocal(token) {
      const job = page;
      if (job?.token !== token || job.url !== pageUrl(true) || !job.mutations) return null;
      if (!job.scheduler) {
        job.first = true;
        job.scheduler = schedule(job.nodes, job.restoredNodes, job.discovered);
      }
      return localResponse(job);
    },

    apply(token, translations) {
      if (page?.token !== token || page.applied || page.nodes.length !== translations.length) return 0;
      return applyTranslations(token, translations.entries());
    },

    applyLocal(token, translations) {
      if (page?.token !== token || page.url !== pageUrl(true) || !page.scheduler) return null;
      const completed = page.scheduler.complete(translations);
      page.scheduler.remember(completed);
      if (!page.applied) {
        const changed = applyTranslations(token, completed);
        // Present the first results before writing a larger batch of cached text.
        return changed ? finishBatch(page, [], changed) : localResponse(page);
      }
      return localResponse(page, completed);
    },

    finishLocal(token) {
      if (page?.token !== token) return false;
      stopLocal(page);
      return true;
    },

    compareLocalParagraph(token) {
      if (page?.token !== token || !page.local || page.url !== pageUrl(true)) return null;
      let target = page.comparisonTarget;
      page.comparisonTarget = undefined;
      if (target?.nodeType === Node.TEXT_NODE) target = target.parentElement;
      if (target?.nodeType !== Node.ELEMENT_NODE || !document.body?.contains(target)) return null;
      while (target !== document.body && !contextBlocks.has(target.localName)) {
        target = target.parentElement;
      }
      if (target === document.body) return null;
      const original = paragraphText(page, target, true);
      const translation = paragraphText(page, target, false);
      return original && translation && original !== translation ? {original, translation} : null;
    },

    restore(token) {
      if (page?.token !== token) return false;
      this.finishLocal(token);
      if (page.captureComparisonTarget) {
        document.removeEventListener('contextmenu', page.captureComparisonTarget, true);
      }
      const snapshot = page.local && page.url === pageUrl(true) ? new WeakMap() : undefined;
      let cachedNodes = 0;
      let cachedCharacters = 0;
      for (const [block, edit] of page.contextEdits ?? []) {
        if (matchesContextEdit(block, edit)) {
          orderChildren(block, edit.before);
        }
      }
      for (const {node, original, translated, inserted} of page.writes.values()) {
        if (!node.isConnected || node.data !== translated) continue;
        if (inserted) {
          node.remove();
          continue;
        }
        node.data = original;
        const size = original.length + translated.length;
        if (snapshot && cachedNodes < 12000 && cachedCharacters + size <= 2000000) {
          snapshot.set(node, {original, translated});
          cachedNodes++;
          cachedCharacters += size;
        }
      }
      restored = cachedNodes ? {url: page.url, nodes: snapshot} : undefined;
      page = undefined;
      return true;
    },
  };
})()
