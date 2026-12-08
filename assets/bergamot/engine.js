(() => {
  async function resource(name) {
    const response = await fetch(new URL(name, location.href));
    if (!response.ok) throw new Error(`Unable to load Bergamot ${name}`);
    return response;
  }

  function readModel() {
    return Promise.all(['model', 'lex', 'srcvocab', 'trgvocab'].map(async name => {
      const response = await resource(name);
      return new Uint8Array(await response.arrayBuffer());
    }));
  }

  async function compileRuntime() {
    const response = await resource('bergamot.wasm');
    if (typeof WebAssembly.compileStreaming === 'function' &&
        response.headers.get('content-type') === 'application/wasm') {
      return WebAssembly.compileStreaming(response);
    }
    return WebAssembly.compile(await response.arrayBuffer());
  }

  // This factory runs both in the local engine renderer and in its worker.
  async function createTranslator(runtime, files) {
    const initializing = new Promise((resolve, reject) => {
      const instance = loadBergamot({
        INITIAL_MEMORY: 41943040,
        instantiateWasm(imports, receiveInstance) {
          Promise.resolve(runtime).then(async compiled => {
            const wasm = await WebAssembly.instantiate(compiled, imports);
            receiveInstance(wasm, compiled);
          }).catch(reject);
          return {};
        },
        print() {},
        printErr() {},
        onAbort: reject,
        onRuntimeInitialized: () => queueMicrotask(() => resolve(instance)),
      });
    });
    const [module, [modelBytes, lex, source, target]] = await Promise.all([initializing, files]);

    function aligned(bytes, alignment) {
      const memory = new module.AlignedMemory(bytes.length, alignment);
      memory.getByteArrayView().set(bytes);
      return memory;
    }

    const weights = aligned(modelBytes, 256);
    const shortlist = aligned(lex, 64);
    const sourceVocabulary = aligned(source, 64);
    const targetVocabulary = aligned(target, 64);
    const vocabularies = new module.AlignedMemoryList();
    vocabularies.push_back(sourceVocabulary);
    vocabularies.push_back(targetVocabulary);
    const config = [
      'beam-size: 1',
      'normalize: 1.0',
      'word-penalty: 0',
      'max-length-break: 128',
      'mini-batch-words: 1024',
      'workspace: 128',
      'max-length-factor: 2.0',
      'skip-cost: true',
      'cpu-threads: 0',
      'quiet: true',
      'quiet-translation: true',
      'gemm-precision: int8shiftAlphaAll',
    ].join('\n');
    let model;
    try {
      model = new module.TranslationModel(
        'en', 'zh', config, weights, shortlist, vocabularies, null,
      );
    } finally {
      vocabularies.delete();
      sourceVocabulary.delete();
      targetVocabulary.delete();
      shortlist.delete();
      weights.delete();
    }

    const service = new module.BlockingService({cacheSize: 0});
    function infer(texts) {
      const messages = new module.VectorString();
      const options = new module.VectorResponseOptions();
      let responses;
      try {
        for (const text of texts) {
          messages.push_back(text);
          options.push_back({qualityScores: false, alignment: false, html: false});
        }
        responses = service.translate(model, messages, options);
        return Array.from({length: responses.size()}, (_, index) => {
          const response = responses.get(index);
          try {
            return response.getTranslatedText();
          } finally {
            response.delete();
          }
        });
      } finally {
        responses?.delete();
        options.delete();
        messages.delete();
      }
    }

    const captions = new Map([
      ['save as', '另存为'],
      ['sign in', '登录'],
      ['log in', '登录'],
      ['sign out', '退出登录'],
      ['log out', '退出登录'],
      ['keep me signed in', '保持登录'],
      ['keep me logged in', '保持登录'],
    ]);
    const captionNames = [...captions.keys()].join('|');
    const followingCaption = String.raw`(?=$|[.,;:!?)]|\s+(?:to|and|or|then|until)\b)`;
    const namedCaption = new RegExp(
      String.raw`\b((?:click(?:ing)?|tap(?:ping)?|select(?:ing)?|choos(?:e|ing))\s+(?:the\s+)?)` +
      String.raw`(?:["“‘'](${captionNames})(\.{3}|…)?["”’']|(${captionNames})(\.{3}|…)?${followingCaption})`,
      'gi',
    );
    const captionTokens = /\bZX\s*9\d+\b/gi;

    function exactCaption(text) {
      const trimmed = text.trim();
      const match = /^(.+?)(\.{3}|…)?$/u.exec(trimmed);
      if (!match) return undefined;
      const caption = captions.get(match[1].toLowerCase());
      if (!caption) return undefined;
      const start = text.indexOf(trimmed);
      return text.slice(0, start) + caption + (match[2] ?? '') + text.slice(start + trimmed.length);
    }

    function prepareMessage(source) {
      const labels = new Map();
      if (source.match(captionTokens)) return {source, text: source, labels};
      const text = source.replace(namedCaption, (match, verb, quoted, quotedDots, plain, plainDots) => {
        if (labels.size >= 8) return match;
        const token = `ZX9${labels.size + 1}`;
        labels.set(token, captions.get((quoted ?? plain).toLowerCase()) + (quotedDots ?? plainDots ?? ''));
        return verb + token;
      });
      return {source, text, labels};
    }

    function restoreCaptions(text, labels) {
      const remaining = new Map(labels);
      let valid = true;
      const translation = text.replace(captionTokens, token => {
        const label = remaining.get(token);
        if (label === undefined) {
          valid = false;
          return token;
        }
        remaining.delete(token);
        return label;
      });
      return valid && remaining.size === 0 ? translation : undefined;
    }

    return texts => {
      const results = texts.map(exactCaption);
      const pending = [];
      for (const [index, source] of texts.entries()) {
        if (results[index] === undefined) pending.push({index, ...prepareMessage(source)});
      }
      if (!pending.length) return results;

      const decoded = infer(pending.map(item => item.text));
      const retry = [];
      for (const [offset, item] of pending.entries()) {
        const text = decoded[offset];
        const translation = item.labels.size ? restoreCaptions(text, item.labels) : text;
        if (translation === undefined) retry.push(item);
        else results[item.index] = translation;
      }
      if (retry.length) {
        const fallback = infer(retry.map(item => item.source));
        for (const [offset, item] of retry.entries()) results[item.index] = fallback[offset];
      }
      return results;
    };
  }

  function runWorker() {
    let translate;
    self.onmessage = async ({data}) => {
      try {
        if (data.files) {
          translate = await createTranslator(data.runtime, data.files);
          self.postMessage({result: true});
        } else {
          self.postMessage({result: translate(data.texts)});
        }
      } catch {
        self.postMessage({error: true});
      }
    };
  }

  function callWorker(worker, message, transfer = []) {
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => finish(false), 20000);
      function finish(success, result) {
        clearTimeout(timer);
        worker.onmessage = worker.onerror = worker.onmessageerror = null;
        if (success) resolve(result);
        else reject(new Error('Bergamot worker did not finish'));
      }
      worker.onmessage = ({data}) => finish(!data.error, data.result);
      worker.onerror = event => {
        event.preventDefault();
        finish(false);
      };
      worker.onmessageerror = () => finish(false);
      try {
        worker.postMessage(message, transfer);
      } catch {
        finish(false);
      }
    });
  }

  let primary;
  let runtime;
  let startupFiles;
  let releaseStartupFiles;
  let secondary;
  let warming = false;
  let idleTimer;
  let recentCharacters = 0;
  let lastBatchTime = 0;
  let workerAllowed = typeof Worker === 'function' &&
    navigator.hardwareConcurrency >= 8 && navigator.deviceMemory >= 8;

  function keepWorker(worker) {
    clearTimeout(idleTimer);
    idleTimer = setTimeout(() => {
      if (secondary !== worker) return;
      secondary = undefined;
      recentCharacters = 0;
      worker.terminate();
    }, 30000);
  }

  async function warmWorker() {
    warming = true;
    let worker;
    let url;
    try {
      const files = startupFiles ?? await readModel();
      startupFiles = undefined;
      clearTimeout(releaseStartupFiles);
      const code = [loadBergamot.toString(), createTranslator.toString(), `(${runWorker})()`].join('\n');
      url = URL.createObjectURL(new Blob([code], {type: 'text/javascript'}));
      worker = new Worker(url);
      const ready = await callWorker(worker, {runtime, files}, files.map(file => file.buffer));
      if (ready !== true) throw new Error('Unable to start Bergamot worker');
      secondary = worker;
      keepWorker(worker);
    } catch {
      worker?.terminate();
      workerAllowed = false;
    } finally {
      if (url) URL.revokeObjectURL(url);
      warming = false;
    }
  }

  return {
    async start() {
      const compiling = compileRuntime();
      const reading = readModel();
      primary = await createTranslator(compiling, reading);
      runtime = await compiling;
      if (workerAllowed) {
        // Keep the initial buffers briefly so an early worker can take ownership.
        startupFiles = await reading;
        clearTimeout(releaseStartupFiles);
        releaseStartupFiles = setTimeout(() => { startupFiles = undefined; }, 8000);
      }
      return true;
    },

    async translate(texts) {
      const size = texts.reduce((sum, text) => sum + text.length, 0);
      if (workerAllowed && texts.length >= 4 && size >= 480) {
        const now = performance.now();
        if (now - lastBatchTime > 8000) recentCharacters = 0;
        lastBatchTime = now;
        recentCharacters += size;
        if (!secondary && !warming && recentCharacters >= 3200) void warmWorker();
      }
      const worker = secondary;
      if (!worker || texts.length < 4 || size < 480) return primary(texts);

      let cut = 1;
      let prefix = texts[0].length;
      while (cut < texts.length - 1 && prefix + texts[cut].length / 2 < size / 2) {
        prefix += texts[cut++].length;
      }
      if (Math.min(prefix, size - prefix) < size / 4) return primary(texts);

      clearTimeout(idleTimer);
      const rest = texts.slice(cut);
      const translatedRest = callWorker(worker, {texts: rest}).catch(() => null);
      try {
        const translatedPrefix = primary(texts.slice(0, cut));
        const suffix = await translatedRest;
        if (Array.isArray(suffix) && suffix.length === rest.length) {
          keepWorker(worker);
          return translatedPrefix.concat(suffix);
        }
        workerAllowed = false;
        secondary = undefined;
        worker.terminate();
        return translatedPrefix.concat(primary(rest));
      } catch (error) {
        secondary = undefined;
        worker.terminate();
        throw error;
      }
    },
  };
})()
