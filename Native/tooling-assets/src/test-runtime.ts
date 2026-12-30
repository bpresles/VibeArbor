import "./jsc-prereqs";
import * as chai from "chai";
import { format as rawPrettyFormat, plugins as prettyFormatPlugins } from "pretty-format";
import FakeTimers from "@sinonjs/fake-timers";
import * as linkedom from "linkedom";
const { parseHTML } = linkedom;

type AnyRecord = Record<string, any>;

let linkedomNamesRestored = false;
function restoreLinkedomClassNames() {
  if (linkedomNamesRestored) return;
  linkedomNamesRestored = true;
  for (const [exportName, exported] of Object.entries(linkedom)) {
    if (typeof exported !== "function") continue;
    if (exported.name !== exportName) {
      try {
        Object.defineProperty(exported, "name", { value: exportName, configurable: true });
      } catch {}
    }
    const protoCtor = (exported as AnyRecord).prototype?.constructor;
    if (typeof protoCtor === "function" && protoCtor !== exported && protoCtor.name !== exportName) {
      try {
        Object.defineProperty(protoCtor, "name", { value: exportName, configurable: true });
      } catch {}
    }
  }
}

const DEFAULT_PRETTY_PLUGINS = [
  (prettyFormatPlugins as AnyRecord).ReactTestComponent,
  (prettyFormatPlugins as AnyRecord).ReactElement,
  (prettyFormatPlugins as AnyRecord).DOMElement,
  (prettyFormatPlugins as AnyRecord).DOMCollection,
  (prettyFormatPlugins as AnyRecord).Immutable,
  (prettyFormatPlugins as AnyRecord).AsymmetricMatcher,
].filter(Boolean);

function prettyFormat(value: unknown, options?: AnyRecord): string {
  const opts = options ? { ...options } : {};
  if (!opts.plugins && DEFAULT_PRETTY_PLUGINS.length > 0) {
    opts.plugins = DEFAULT_PRETTY_PLUGINS;
  }
  return rawPrettyFormat(value, opts);
}

function wrapClockWithMicrotaskFlush(clock: AnyRecord, targetGlobal: AnyRecord): AnyRecord {
  const flush = () => {
    if (typeof targetGlobal.__vaDrainMicrotasks === "function") {
      targetGlobal.__vaDrainMicrotasks();
    }
  };
  for (const method of ["tickAsync", "runAllAsync", "runToLastAsync", "nextAsync"]) {
    const orig = clock[method];
    if (typeof orig === "function") {
      clock[method] = function (...args: any[]) {
        flush();
        return Promise.resolve(orig.apply(this, args)).then((res: any) => {
          flush();
          return res;
        });
      };
    }
  }
  return clock;
}

function createFakeTimers(targetGlobal: AnyRecord = globalThis) {
  const env = FakeTimers.withGlobal(targetGlobal as any);
  return {
    install(config?: AnyRecord) {
      const defaults: AnyRecord = {
        shouldAdvanceTime: false,
        toFake: [
          "setTimeout",
          "clearTimeout",
          "setInterval",
          "clearInterval",
          "setImmediate",
          "clearImmediate",
          "Date",
          "performance",
          "requestAnimationFrame",
          "cancelAnimationFrame",
        ],
      };
      // Only fake APIs present on targetGlobal (or core timer APIs)
      const requested: string[] = Array.isArray(config?.toFake)
        ? config.toFake
        : defaults.toFake;
      const toFake = requested.filter(
        (name) =>
          name === "Date" ||
          name === "setTimeout" ||
          name === "clearTimeout" ||
          name === "setInterval" ||
          name === "clearInterval" ||
          typeof targetGlobal[name] === "function"
      );
      const clock = env.install({ ...defaults, ...(config || {}), toFake });
      return wrapClockWithMicrotaskFlush(clock as AnyRecord, targetGlobal);
    },
    createClock(now?: number | Date, loopLimit?: number) {
      const clock = env.createClock(now, loopLimit);
      return wrapClockWithMicrotaskFlush(clock as AnyRecord, targetGlobal);
    },
  };
}

function installDOMEnvironment(kind: string = "linkedom", options?: { url?: string }) {
  restoreLinkedomClassNames();
  const normalizedKind = String(kind || "linkedom").toLowerCase();
  const g = globalThis as AnyRecord;

  // Tear down any previous active environment before installing a fresh one.
  if (g.__vibearborDOMEnv && typeof g.__vibearborDOMEnv.teardown === "function") {
    try {
      g.__vibearborDOMEnv.teardown();
    } catch {
      // Ignore cleanup errors from prior test files.
    }
  }

  const dom = parseHTML(
    "<!doctype html><html><head><title></title></head><body></body></html>"
  ) as AnyRecord;
  const win: AnyRecord = dom.window || dom;
  const doc: AnyRecord = dom.document;

  try {
    const dsCtor = doc?.body?.dataset?.constructor;
    if (typeof dsCtor === "function" && dsCtor.name !== "DOMStringMap") {
      Object.defineProperty(dsCtor, "name", { value: "DOMStringMap", configurable: true });
    }
  } catch {}

  type SavedPrototypePatch = {
    target: object;
    key: PropertyKey;
    descriptor: PropertyDescriptor | undefined;
  };
  const prototypePatches: SavedPrototypePatch[] = [];
  const patchProperty = (
    target: object | undefined | null,
    key: PropertyKey,
    descriptor: PropertyDescriptor
  ) => {
    if (!target) return;
    const prev = Object.getOwnPropertyDescriptor(target, key);
    if (prev && !prev.configurable) return;
    prototypePatches.push({ target, key, descriptor: prev });
    Object.defineProperty(target, key, descriptor);
  };

  const BaseEvent =
    dom.Event ||
    g.Event ||
    class FallbackEvent {
      type: string;
      bubbles: boolean;
      cancelable: boolean;
      composed: boolean;
      defaultPrevented = false;
      target: any = null;
      currentTarget: any = null;
      eventPhase = 0;
      timeStamp = Date.now();
      constructor(type: string, init: AnyRecord = {}) {
        this.type = String(type);
        this.bubbles = Boolean(init.bubbles);
        this.cancelable = Boolean(init.cancelable);
        this.composed = Boolean(init.composed);
      }
      preventDefault() {
        if (this.cancelable) this.defaultPrevented = true;
      }
      stopPropagation() {}
      stopImmediatePropagation() {}
    };

  const BaseCustomEvent =
    dom.CustomEvent ||
    g.CustomEvent ||
    class FallbackCustomEvent extends BaseEvent {
      detail: unknown;
      constructor(type: string, init: AnyRecord = {}) {
        super(type, init);
        this.detail = init.detail !== undefined ? init.detail : null;
      }
    };

  const BasePopStateEvent =
    dom.PopStateEvent ||
    class ShimPopStateEvent extends BaseEvent {
      state: unknown;
      constructor(type: string, init: AnyRecord = {}) {
        super(type, init);
        this.state = init.state !== undefined ? init.state : null;
      }
    };

  class ShimUIEvent extends BaseEvent {
    view: any;
    detail: number;
    constructor(type: string, init: AnyRecord = {}) {
      super(type, init);
      this.view = init.view ?? win;
      this.detail = typeof init.detail === "number" ? init.detail : 0;
    }
  }

  class ShimMouseEvent extends ShimUIEvent {
    button: number;
    buttons: number;
    clientX: number;
    clientY: number;
    screenX: number;
    screenY: number;
    pageX: number;
    pageY: number;
    ctrlKey: boolean;
    shiftKey: boolean;
    altKey: boolean;
    metaKey: boolean;
    relatedTarget: any;
    constructor(type: string, init: AnyRecord = {}) {
      super(type, init);
      this.button = typeof init.button === "number" ? init.button : 0;
      this.buttons = typeof init.buttons === "number" ? init.buttons : 0;
      this.clientX = typeof init.clientX === "number" ? init.clientX : 0;
      this.clientY = typeof init.clientY === "number" ? init.clientY : 0;
      this.screenX = typeof init.screenX === "number" ? init.screenX : 0;
      this.screenY = typeof init.screenY === "number" ? init.screenY : 0;
      this.pageX = typeof init.pageX === "number" ? init.pageX : this.clientX;
      this.pageY = typeof init.pageY === "number" ? init.pageY : this.clientY;
      this.ctrlKey = Boolean(init.ctrlKey);
      this.shiftKey = Boolean(init.shiftKey);
      this.altKey = Boolean(init.altKey);
      this.metaKey = Boolean(init.metaKey);
      this.relatedTarget = init.relatedTarget ?? null;
    }
  }

  class ShimPointerEvent extends ShimMouseEvent {
    pointerId: number;
    pointerType: string;
    isPrimary: boolean;
    constructor(type: string, init: AnyRecord = {}) {
      super(type, init);
      this.pointerId = typeof init.pointerId === "number" ? init.pointerId : 1;
      this.pointerType = typeof init.pointerType === "string" ? init.pointerType : "mouse";
      this.isPrimary = init.isPrimary !== undefined ? Boolean(init.isPrimary) : true;
    }
  }

  class ShimKeyboardEvent extends ShimUIEvent {
    key: string;
    code: string;
    keyCode: number;
    which: number;
    location: number;
    repeat: boolean;
    ctrlKey: boolean;
    shiftKey: boolean;
    altKey: boolean;
    metaKey: boolean;
    constructor(type: string, init: AnyRecord = {}) {
      super(type, init);
      this.key = init.key !== undefined ? String(init.key) : "";
      this.code = init.code !== undefined ? String(init.code) : "";
      this.keyCode = typeof init.keyCode === "number" ? init.keyCode : 0;
      this.which = typeof init.which === "number" ? init.which : this.keyCode;
      this.location = typeof init.location === "number" ? init.location : 0;
      this.repeat = Boolean(init.repeat);
      this.ctrlKey = Boolean(init.ctrlKey);
      this.shiftKey = Boolean(init.shiftKey);
      this.altKey = Boolean(init.altKey);
      this.metaKey = Boolean(init.metaKey);
    }
  }

  class ShimFocusEvent extends ShimUIEvent {
    relatedTarget: any;
    constructor(type: string, init: AnyRecord = {}) {
      super(type, init);
      this.relatedTarget = init.relatedTarget ?? null;
    }
  }

  class ShimInputEvent extends ShimUIEvent {
    data: string | null;
    inputType: string;
    isComposing: boolean;
    constructor(type: string, init: AnyRecord = {}) {
      super(type, init);
      this.data = init.data !== undefined ? init.data : null;
      this.inputType = typeof init.inputType === "string" ? init.inputType : "";
      this.isComposing = Boolean(init.isComposing);
    }
  }

  const MutationObserverImpl =
    dom.MutationObserver ||
    class ShimMutationObserver {
      private _callback: (records: any[], observer: any) => void;
      private _records: any[] = [];
      constructor(callback: (records: any[], observer: any) => void) {
        if (typeof callback !== "function") {
          throw new TypeError("MutationObserver callback must be a function");
        }
        this._callback = callback;
      }
      observe(_target: any, _options?: AnyRecord) {}
      disconnect() {
        this._records = [];
      }
      takeRecords() {
        const out = this._records.slice();
        this._records = [];
        return out;
      }
    };

  const RangeImpl =
    dom.Range ||
    class ShimRange {
      startContainer: any = doc?.body ?? null;
      startOffset = 0;
      endContainer: any = doc?.body ?? null;
      endOffset = 0;
      collapsed = true;
      setStart(node: any, offset: number) {
        this.startContainer = node;
        this.startOffset = offset;
      }
      setEnd(node: any, offset: number) {
        this.endContainer = node;
        this.endOffset = offset;
      }
      selectNode(node: any) {
        this.startContainer = node;
        this.endContainer = node;
      }
      selectNodeContents(node: any) {
        this.startContainer = node;
        this.endContainer = node;
      }
      collapse(toStart: boolean = false) {
        if (toStart) this.endContainer = this.startContainer;
        else this.startContainer = this.endContainer;
        this.collapsed = true;
      }
      cloneRange() {
        const r = new RangeImpl();
        r.startContainer = this.startContainer;
        r.startOffset = this.startOffset;
        r.endContainer = this.endContainer;
        r.endOffset = this.endOffset;
        r.collapsed = this.collapsed;
        return r;
      }
      getBoundingClientRect() {
        return { top: 0, left: 0, bottom: 0, right: 0, width: 0, height: 0, x: 0, y: 0 };
      }
      getClientRects() {
        return [];
      }
      createContextualFragment(html: string) {
        const frag = doc.createDocumentFragment();
        const wrapper = doc.createElement("div");
        wrapper.innerHTML = String(html);
        while (wrapper.firstChild) {
          frag.appendChild(wrapper.firstChild);
        }
        return frag;
      }
    };

  if (doc && typeof doc.createRange !== "function") {
    doc.createRange = () => new RangeImpl();
  }

  const getComputedStyleImpl =
    dom.getComputedStyle ||
    ((el: any) => {
      const style = (el && el.style) || {};
      return {
        display: style.display || "block",
        visibility: style.visibility || "visible",
        opacity: style.opacity !== undefined && style.opacity !== "" ? String(style.opacity) : "1",
        pointerEvents: style.pointerEvents || "auto",
        getPropertyValue(prop: string) {
          if (typeof style.getPropertyValue === "function") {
            const val = style.getPropertyValue(prop);
            if (val) return val;
          }
          const camel = String(prop).replace(/-([a-z])/g, (_, ch) => ch.toUpperCase());
          return style[camel] || "";
        },
      };
    });

  const rafImpl =
    dom.requestAnimationFrame ||
    ((cb: (time: number) => void) => {
      const nowFn = typeof g.performance?.now === "function" ? () => g.performance.now() : () => Date.now();
      return g.setTimeout(() => cb(nowFn()), 16);
    });

  const cafImpl =
    dom.cancelAnimationFrame ||
    ((id: any) => {
      return g.clearTimeout(id);
    });

  const NodeFilterImpl = dom.NodeFilter || {
    SHOW_ALL: -1,
    SHOW_ELEMENT: 1,
    SHOW_TEXT: 4,
    SHOW_COMMENT: 128,
    FILTER_ACCEPT: 1,
    FILTER_REJECT: 2,
    FILTER_SKIP: 3,
  };

  const navigatorObj = dom.navigator || {
    userAgent: "Mozilla/5.0 (VibeArbor-Linkedom/1.0)",
    language: "en-US",
    languages: ["en-US"],
    platform: "MacIntel",
  };

  class StorageImpl {
    private store = new Map<string, string>();
    get length(): number {
      return this.store.size;
    }
    key(index: number): string | null {
      const idx = Number(index);
      if (!Number.isFinite(idx) || idx < 0) return null;
      const keys = Array.from(this.store.keys());
      return idx < keys.length ? keys[idx] : null;
    }
    getItem(key: string): string | null {
      const k = String(key);
      return this.store.has(k) ? (this.store.get(k) ?? null) : null;
    }
    setItem(key: string, value: string): void {
      this.store.set(String(key), String(value));
    }
    removeItem(key: string): void {
      this.store.delete(String(key));
    }
    clear(): void {
      this.store.clear();
    }
  }

  const localStorageImpl = new StorageImpl();
  const sessionStorageImpl = new StorageImpl();

  const initialURLRaw =
    options && typeof options.url === "string" && options.url.trim().length > 0
      ? options.url.trim()
      : "http://localhost/";
  let currentURL: URL;
  try {
    currentURL = new URL(initialURLRaw);
  } catch {
    currentURL = new URL("http://localhost/");
  }

  const locationImpl: AnyRecord = {
    get href() {
      return currentURL.href;
    },
    set href(v: string) {
      currentURL = new URL(String(v), currentURL.href);
    },
    get origin() {
      return currentURL.origin;
    },
    get protocol() {
      return currentURL.protocol;
    },
    set protocol(v: string) {
      currentURL.protocol = String(v);
    },
    get host() {
      return currentURL.host;
    },
    set host(v: string) {
      currentURL.host = String(v);
    },
    get hostname() {
      return currentURL.hostname;
    },
    set hostname(v: string) {
      currentURL.hostname = String(v);
    },
    get port() {
      return currentURL.port;
    },
    set port(v: string) {
      currentURL.port = String(v);
    },
    get pathname() {
      return currentURL.pathname;
    },
    set pathname(v: string) {
      currentURL.pathname = String(v);
    },
    get search() {
      return currentURL.search;
    },
    set search(v: string) {
      currentURL.search = String(v);
    },
    get hash() {
      return currentURL.hash;
    },
    set hash(v: string) {
      currentURL.hash = String(v);
    },
    assign(url: string) {
      currentURL = new URL(String(url), currentURL.href);
    },
    replace(url: string) {
      currentURL = new URL(String(url), currentURL.href);
    },
    reload() {},
    toString() {
      return currentURL.href;
    },
  };

  const historyImpl: AnyRecord = {
    length: 1,
    state: null as unknown,
    scrollRestoration: "auto",
    back() {},
    forward() {},
    go() {},
    pushState(state: unknown, _unused: string, url?: string | URL | null) {
      this.state = state ?? null;
      if (url !== undefined && url !== null) {
        currentURL = new URL(String(url), currentURL.href);
      }
    },
    replaceState(state: unknown, _unused: string, url?: string | URL | null) {
      this.state = state ?? null;
      if (url !== undefined && url !== null) {
        currentURL = new URL(String(url), currentURL.href);
      }
    },
  };

  // Ensure reliable window EventTarget behavior for custom Event / CustomEvent / PopStateEvent
  type ListenerEntry = {
    listener: AnyRecord | ((ev: any) => void);
    capture: boolean;
    once: boolean;
  };
  const winListeners = new Map<string, ListenerEntry[]>();
  const normalizeListenerOpts = (opts: unknown): { capture: boolean; once: boolean } => {
    if (typeof opts === "boolean") return { capture: opts, once: false };
    if (opts && typeof opts === "object") {
      const rec = opts as AnyRecord;
      return { capture: Boolean(rec.capture), once: Boolean(rec.once) };
    }
    return { capture: false, once: false };
  };
  const winAddEventListener = (type: string, listener: any, options?: unknown) => {
    if (!listener || (typeof listener !== "function" && typeof listener.handleEvent !== "function")) return;
    const t = String(type);
    const { capture, once } = normalizeListenerOpts(options);
    const list = winListeners.get(t) ?? [];
    const exists = list.some((item) => item.listener === listener && item.capture === capture);
    if (!exists) {
      list.push({ listener, capture, once });
      winListeners.set(t, list);
    }
  };
  const winRemoveEventListener = (type: string, listener: any, options?: unknown) => {
    const t = String(type);
    const { capture } = normalizeListenerOpts(options);
    const list = winListeners.get(t);
    if (!list) return;
    const next = list.filter((item) => !(item.listener === listener && item.capture === capture));
    if (next.length > 0) winListeners.set(t, next);
    else winListeners.delete(t);
  };
  const winDispatchEvent = (event: any): boolean => {
    if (!event || typeof event.type !== "string") return true;
    try {
      if (event.target == null) event.target = win;
      event.currentTarget = win;
    } catch {}
    let stoppedImmediate = false;
    const origStopImm = typeof event.stopImmediatePropagation === "function"
      ? event.stopImmediatePropagation.bind(event)
      : null;
    try {
      event.stopImmediatePropagation = () => {
        stoppedImmediate = true;
        if (origStopImm) origStopImm();
      };
    } catch {}

    const snapshot = [...(winListeners.get(event.type) ?? [])];
    for (const entry of snapshot) {
      if (stoppedImmediate) break;
      if (entry.once) {
        winRemoveEventListener(event.type, entry.listener, entry.capture);
      }
      if (typeof entry.listener === "function") {
        entry.listener.call(win, event);
      } else if (typeof entry.listener.handleEvent === "function") {
        entry.listener.handleEvent(event);
      }
    }
    return !event.defaultPrevented;
  };

  // Ensure input/textarea/select prototypes have configurable `value` getter/setter descriptors
  // (needed by @testing-library/dom `fireEvent.change` and controlled React components).
  const fallbackValueMap = new WeakMap<object, string>();
  const ensureValueDescriptor = (ctor: AnyRecord | undefined, isSelect: boolean) => {
    const proto = ctor?.prototype;
    if (!proto) return;
    const desc = Object.getOwnPropertyDescriptor(proto, "value");
    if (desc && typeof desc.get === "function" && typeof desc.set === "function" && desc.configurable) {
      return;
    }
    if (desc && !desc.configurable) return;
    const origGet = desc?.get;
    const origSet = desc?.set;
    patchProperty(proto, "value", {
      configurable: true,
      enumerable: desc?.enumerable ?? false,
      get(this: AnyRecord) {
        if (isSelect) {
          const opts: AnyRecord[] = Array.from(this.options ?? this.querySelectorAll?.("option") ?? []);
          const selectedOpt = opts.find((o) => Boolean(o.selected) || o.hasAttribute?.("selected"));
          if (selectedOpt) {
            return selectedOpt.value !== undefined ? String(selectedOpt.value) : String(selectedOpt.textContent ?? "");
          }
          if (fallbackValueMap.has(this)) {
            return fallbackValueMap.get(this) ?? "";
          }
          if (opts.length > 0 && !this.hasAttribute?.("multiple")) {
            const first = opts[0];
            return first.value !== undefined ? String(first.value) : String(first.textContent ?? "");
          }
          const orig = origGet ? origGet.call(this) : undefined;
          return orig !== undefined && orig !== null ? String(orig) : "";
        }
        if (origGet) {
          const v = origGet.call(this);
          if (v !== undefined && v !== null) return String(v);
        }
        return fallbackValueMap.get(this) ?? (this.getAttribute?.("value") ?? "");
      },
      set(this: AnyRecord, nextVal: unknown) {
        const str = nextVal === undefined || nextVal === null ? "" : String(nextVal);
        fallbackValueMap.set(this, str);
        if (isSelect) {
          const opts: AnyRecord[] = Array.from(this.options ?? this.querySelectorAll?.("option") ?? []);
          for (const opt of opts) {
            const optVal = opt.value !== undefined ? String(opt.value) : String(opt.textContent ?? "");
            const match = optVal === str;
            try { opt.selected = match; } catch {}
            if (match) opt.setAttribute?.("selected", "");
            else opt.removeAttribute?.("selected");
          }
        }
        if (origSet) {
          origSet.call(this, str);
        } else if (!isSelect && typeof this.setAttribute === "function") {
          this.setAttribute("value", str);
        }
      },
    });
  };
  ensureValueDescriptor(dom.HTMLInputElement, false);
  ensureValueDescriptor(dom.HTMLTextAreaElement, false);
  ensureValueDescriptor(dom.HTMLSelectElement, true);

  // Ensure `<details>` elements expose boolean `.open` synced with `open` attribute and toggle on `<summary>` click.
  const installDetailsOpenDescriptor = (proto: AnyRecord | undefined, gateByTagName: boolean) => {
    if (!proto) return;
    const desc = Object.getOwnPropertyDescriptor(proto, "open");
    if (desc && !desc.configurable) return;
    if (desc && typeof desc.get === "function" && typeof desc.set === "function") return;
    patchProperty(proto, "open", {
      configurable: true,
      enumerable: false,
      get(this: AnyRecord) {
        if (gateByTagName && String(this.tagName || "").toUpperCase() !== "DETAILS") {
          return undefined;
        }
        return Boolean(this.hasAttribute?.("open"));
      },
      set(this: AnyRecord, val: unknown) {
        if (gateByTagName && String(this.tagName || "").toUpperCase() !== "DETAILS") {
          return;
        }
        if (val) this.setAttribute?.("open", "");
        else this.removeAttribute?.("open");
      },
    });
  };
  installDetailsOpenDescriptor(dom.HTMLDetailsElement?.prototype, false);
  installDetailsOpenDescriptor(dom.HTMLElement?.prototype, true);

  const forwardedLabelClickEvents = new WeakSet<object>();
  if (doc && typeof doc.addEventListener === "function") {
    doc.addEventListener("click", (ev: AnyRecord) => {
      if (ev?.defaultPrevented || (ev && forwardedLabelClickEvents.has(ev))) return;
      const target = ev?.target as AnyRecord | null;
      const summary = target?.closest ? target.closest("summary") : (String(target?.tagName || "").toUpperCase() === "SUMMARY" ? target : null);
      if (summary && summary.parentElement && String(summary.parentElement.tagName || "").toUpperCase() === "DETAILS") {
        const details = summary.parentElement;
        details.open = !details.open;
      }
    });
  }

  // 2. Track `document.activeElement` + `focus()` / `blur()` (`focus` / `focusin` / `blur` / `focusout`)
  let activeElement: AnyRecord | null = null;
  if (doc) {
    patchProperty(doc, "activeElement", {
      configurable: true,
      enumerable: true,
      get() {
        if (activeElement && activeElement.isConnected && activeElement.ownerDocument === doc) {
          return activeElement;
        }
        activeElement = null;
        return doc.body || null;
      },
    });
  }
  const focusImpl = function (this: AnyRecord) {
    if (!this.isConnected || this === activeElement || this.disabled || this.hasAttribute?.("disabled")) return;
    const prev = doc?.activeElement ?? null;
    activeElement = this;
    if (prev && prev !== doc?.body && prev !== this) {
      prev.dispatchEvent?.(new ShimFocusEvent("blur", { bubbles: false, relatedTarget: this }));
      prev.dispatchEvent?.(new ShimFocusEvent("focusout", { bubbles: true, relatedTarget: this }));
    }
    if (activeElement !== this) return;
    this.dispatchEvent?.(new ShimFocusEvent("focus", { bubbles: false, relatedTarget: prev }));
    this.dispatchEvent?.(new ShimFocusEvent("focusin", { bubbles: true, relatedTarget: prev }));
  };
  const blurImpl = function (this: AnyRecord) {
    if (activeElement !== this) return;
    activeElement = doc?.body || null;
    this.dispatchEvent?.(new ShimFocusEvent("blur", { bubbles: false }));
    this.dispatchEvent?.(new ShimFocusEvent("focusout", { bubbles: true }));
  };
  for (const proto of [dom.HTMLElement?.prototype, dom.Element?.prototype, dom.SVGElement?.prototype]) {
    if (!proto) continue;
    patchProperty(proto, "focus", {
      value: focusImpl,
      writable: true,
      enumerable: false,
      configurable: true,
    });
    patchProperty(proto, "blur", {
      value: blurImpl,
      writable: true,
      enumerable: false,
      configurable: true,
    });
  }

  // 3. `Node.DOCUMENT_POSITION_*` constants & spec-accurate LCA `compareDocumentPosition`
  const DOC_POS_DISCONNECTED = 1;
  const DOC_POS_PRECEDING = 2;
  const DOC_POS_FOLLOWING = 4;
  const DOC_POS_CONTAINS = 8;
  const DOC_POS_CONTAINED_BY = 16;
  const DOC_POS_IMPLEMENTATION_SPECIFIC = 32;
  const docPosConstants: Record<string, number> = {
    DOCUMENT_POSITION_DISCONNECTED: DOC_POS_DISCONNECTED,
    DOCUMENT_POSITION_PRECEDING: DOC_POS_PRECEDING,
    DOCUMENT_POSITION_FOLLOWING: DOC_POS_FOLLOWING,
    DOCUMENT_POSITION_CONTAINS: DOC_POS_CONTAINS,
    DOCUMENT_POSITION_CONTAINED_BY: DOC_POS_CONTAINED_BY,
    DOCUMENT_POSITION_IMPLEMENTATION_SPECIFIC: DOC_POS_IMPLEMENTATION_SPECIFIC,
  };
  for (const target of [dom.Node, dom.Node?.prototype]) {
    if (!target) continue;
    for (const [k, val] of Object.entries(docPosConstants)) {
      patchProperty(target, k, {
        value: val,
        writable: false,
        enumerable: true,
        configurable: true,
      });
    }
  }
  if (dom.Node?.prototype) {
    const disconnectedIds = new WeakMap<object, number>();
    let nextDisconnectedId = 1;
    const getDisconnectedId = (node: object): number => {
      let id = disconnectedIds.get(node);
      if (id === undefined) {
        id = nextDisconnectedId++;
        disconnectedIds.set(node, id);
      }
      return id;
    };
    const buildChain = (node: AnyRecord): AnyRecord[] => {
      const chain: AnyRecord[] = [];
      let cur: AnyRecord | null = node;
      while (cur) {
        chain.push(cur);
        cur = cur.nodeType === 2 ? cur.ownerElement : (cur.parentNode || cur.host || null);
      }
      chain.reverse();
      return chain;
    };
    patchProperty(dom.Node.prototype, "compareDocumentPosition", {
      writable: true,
      enumerable: false,
      configurable: true,
      value(this: AnyRecord, other: AnyRecord) {
        if (this === other) return 0;
        if (!other || typeof other !== "object" || typeof other.nodeType !== "number") {
          return DOC_POS_DISCONNECTED | DOC_POS_IMPLEMENTATION_SPECIFIC | DOC_POS_PRECEDING;
        }
        const chainA = buildChain(this);
        const chainB = buildChain(other);
        if (chainA[0] !== chainB[0]) {
          const dir = getDisconnectedId(this) < getDisconnectedId(other) ? DOC_POS_FOLLOWING : DOC_POS_PRECEDING;
          return DOC_POS_DISCONNECTED | DOC_POS_IMPLEMENTATION_SPECIFIC | dir;
        }
        const minLen = Math.min(chainA.length, chainB.length);
        let i = 0;
        while (i < minLen && chainA[i] === chainB[i]) {
          i++;
        }
        if (i === chainA.length) {
          return DOC_POS_CONTAINED_BY | DOC_POS_FOLLOWING;
        }
        if (i === chainB.length) {
          return DOC_POS_CONTAINS | DOC_POS_PRECEDING;
        }
        const lca = chainA[i - 1];
        const childA = chainA[i];
        const childB = chainB[i];
        if (childA.nodeType === 2 && childB.nodeType === 2) {
          const attrs = Array.from(lca.attributes || []);
          const idxA = attrs.indexOf(childA);
          const idxB = attrs.indexOf(childB);
          if (idxA >= 0 && idxB >= 0) {
            return idxA < idxB
              ? (DOC_POS_IMPLEMENTATION_SPECIFIC | DOC_POS_FOLLOWING)
              : (DOC_POS_IMPLEMENTATION_SPECIFIC | DOC_POS_PRECEDING);
          }
          const dir = getDisconnectedId(childA) < getDisconnectedId(childB) ? DOC_POS_FOLLOWING : DOC_POS_PRECEDING;
          return DOC_POS_IMPLEMENTATION_SPECIFIC | dir;
        }
        if (childA.nodeType === 2 && childB.nodeType !== 2) {
          return DOC_POS_FOLLOWING;
        }
        if (childB.nodeType === 2 && childA.nodeType !== 2) {
          return DOC_POS_PRECEDING;
        }
        const children = lca.childNodes;
        if (children) {
          const idxA = children.indexOf(childA);
          const idxB = children.indexOf(childB);
          if (idxA >= 0 && idxB >= 0) {
            return idxA < idxB ? DOC_POS_FOLLOWING : DOC_POS_PRECEDING;
          }
        }
        let cur = childA.nextSibling;
        while (cur) {
          if (cur === childB) return DOC_POS_FOLLOWING;
          cur = cur.nextSibling;
        }
        return DOC_POS_PRECEDING;
      },
    });
  }

  // 4. Standard HTML global event handler properties (so React 19 `isEventSupported("input")` returns true)
  const globalEventHandlerProps = [
    "oninput",
    "onchange",
    "onclick",
    "onfocus",
    "onblur",
    "onkeydown",
    "onkeyup",
    "onkeypress",
    "onmousedown",
    "onmouseup",
    "onmousemove",
    "onpointerdown",
    "onpointerup",
    "onsubmit",
    "onreset",
    "onselect",
    "onscroll",
    "onwheel",
    "oncontextmenu",
    "oncopy",
    "oncut",
    "onpaste",
    "ondblclick",
    "onmouseenter",
    "onmouseleave",
    "onmouseover",
    "onmouseout",
  ];
  for (const proto of [dom.Document?.prototype, dom.HTMLElement?.prototype]) {
    if (!proto) continue;
    for (const prop of globalEventHandlerProps) {
      if (!(prop in proto)) {
        patchProperty(proto, prop, {
          value: null,
          writable: true,
          enumerable: false,
          configurable: true,
        });
      }
    }
  }

  // 5. `HTMLInputElement.prototype.checked` / `defaultChecked`, checkbox/radio click toggle, `<label>` click forwarding
  const dirtyCheckedMap = new WeakMap<object, boolean>();
  if (dom.HTMLInputElement?.prototype) {
    patchProperty(dom.HTMLInputElement.prototype, "checked", {
      configurable: true,
      enumerable: false,
      get(this: AnyRecord) {
        return dirtyCheckedMap.has(this)
          ? Boolean(dirtyCheckedMap.get(this))
          : Boolean(this.hasAttribute?.("checked"));
      },
      set(this: AnyRecord, value: unknown) {
        dirtyCheckedMap.set(this, Boolean(value));
      },
    });
    patchProperty(dom.HTMLInputElement.prototype, "defaultChecked", {
      configurable: true,
      enumerable: false,
      get(this: AnyRecord) {
        return Boolean(this.hasAttribute?.("checked"));
      },
      set(this: AnyRecord, value: unknown) {
        if (value) this.setAttribute?.("checked", "");
        else this.removeAttribute?.("checked");
      },
    });
  }

  const INTERACTIVE_TAGS = new Set(["A", "BUTTON", "INPUT", "SELECT", "TEXTAREA", "SUMMARY"]);
  const isElementDisabled = (el: AnyRecord | null | undefined): boolean =>
    Boolean(el && (el.disabled || el.hasAttribute?.("disabled")));

  if (dom.Element?.prototype && typeof dom.Element.prototype.dispatchEvent === "function") {
    const origDispatchEvent = dom.Element.prototype.dispatchEvent;
    let inLabelForwarding = false;
    patchProperty(dom.Element.prototype, "dispatchEvent", {
      writable: true,
      enumerable: false,
      configurable: true,
      value(this: AnyRecord, event: AnyRecord) {
        const isClick = event?.type === "click";
        const tagUpper = String(this.tagName || "").toUpperCase();
        const isInputClick = isClick && tagUpper === "INPUT" && !isElementDisabled(this);
        const inputType = isInputClick
          ? String(this.getAttribute?.("type") || this.type || "text").toLowerCase()
          : "";

        let restoreInputState: (() => void) | null = null;
        if (isInputClick && inputType === "checkbox") {
          const wasDirty = dirtyCheckedMap.has(this);
          const prevDirty = dirtyCheckedMap.get(this);
          const prevChecked = Boolean(this.checked);
          dirtyCheckedMap.set(this, !prevChecked);
          restoreInputState = () => {
            if (wasDirty) dirtyCheckedMap.set(this, Boolean(prevDirty));
            else dirtyCheckedMap.delete(this);
          };
        } else if (isInputClick && inputType === "radio") {
          const thisForm = this.closest?.("form") ?? null;
          const scope = thisForm || (this.isConnected ? doc : (this.getRootNode?.() ?? null));
          const radioName = this.getAttribute?.("name");
          const group: AnyRecord[] = [this];
          if (radioName && scope && typeof scope.querySelectorAll === "function") {
            const candidates: AnyRecord[] = Array.from(scope.querySelectorAll('input[type="radio"]'));
            for (const cand of candidates) {
              if (
                cand !== this &&
                cand.getAttribute?.("name") === radioName &&
                (cand.closest?.("form") ?? null) === thisForm &&
                cand.isConnected === this.isConnected
              ) {
                group.push(cand);
              }
            }
          }
          const saved = group.map((el) => ({
            el,
            wasDirty: dirtyCheckedMap.has(el),
            prevDirty: dirtyCheckedMap.get(el),
          }));
          for (const el of group) {
            dirtyCheckedMap.set(el, el === this);
          }
          restoreInputState = () => {
            for (const item of saved) {
              if (item.wasDirty) dirtyCheckedMap.set(item.el, Boolean(item.prevDirty));
              else dirtyCheckedMap.delete(item.el);
            }
          };
        }

        const dispatchResult = origDispatchEvent.call(this, event);
        if (restoreInputState && event?.defaultPrevented) {
          restoreInputState();
        }

        if (isClick && !event?.defaultPrevented && !inLabelForwarding) {
          let label: AnyRecord | null = null;
          let cur: AnyRecord | null = this;
          while (cur) {
            const curTag = String(cur.tagName || "").toUpperCase();
            if (curTag === "LABEL") {
              label = cur;
              break;
            }
            if (INTERACTIVE_TAGS.has(curTag)) {
              break;
            }
            cur = cur.parentElement || null;
          }
          if (label) {
            const hasFor = Boolean(label.hasAttribute?.("for"));
            const forId = hasFor ? label.getAttribute?.("for") : null;
            let control: AnyRecord | null = null;
            if (hasFor) {
              control = forId ? (doc?.getElementById?.(forId) ?? null) : null;
            } else if (typeof label.querySelectorAll === "function") {
              const candidates: AnyRecord[] = Array.from(
                label.querySelectorAll("button, input, select, textarea")
              );
              control =
                candidates.find((cand) => {
                  const cTag = String(cand.tagName || "").toUpperCase();
                  return !(cTag === "INPUT" && String(cand.getAttribute?.("type") || "").toLowerCase() === "hidden");
                }) ?? null;
            }
            if (
              control &&
              !isElementDisabled(control) &&
              control !== this &&
              !control.contains?.(this)
            ) {
              inLabelForwarding = true;
              try {
                const forwardedEv = new ShimMouseEvent("click", { bubbles: true, cancelable: true });
                forwardedLabelClickEvents.add(forwardedEv);
                control.dispatchEvent(forwardedEv);
              } finally {
                inLabelForwarding = false;
              }
            }
          }
        }

        return dispatchResult;
      },
    });
  }

  // 6. HTML5 `innerHTML`/`outerHTML` serialization & `CSSStyleDeclaration` formatting
  const CSS_LENGTH_ZERO_PROPS = new Set([
    "top", "right", "bottom", "left",
    "inset", "inset-block", "inset-block-start", "inset-block-end",
    "inset-inline", "inset-inline-start", "inset-inline-end",
    "width", "height", "min-width", "max-width", "min-height", "max-height",
    "margin", "margin-top", "margin-right", "margin-bottom", "margin-left",
    "padding", "padding-top", "padding-right", "padding-bottom", "padding-left",
    "font-size", "letter-spacing", "word-spacing", "text-indent",
    "border-radius", "border-width",
    "gap", "row-gap", "column-gap",
  ]);
  const sampleStyle = doc?.createElement?.("div")?.style;
  const styleProto = sampleStyle ? Object.getPrototypeOf(sampleStyle) : null;
  if (styleProto) {
    if (typeof styleProto.toString === "function") {
      patchProperty(styleProto, "toString", {
        writable: true,
        enumerable: false,
        configurable: true,
        value(this: AnyRecord) {
          const parts: string[] = [];
          for (const key of this) {
            if (typeof key !== "string") continue;
            const rawVal = typeof this.getPropertyValue === "function" ? this.getPropertyValue(key) : this[key];
            if (rawVal !== "" && rawVal != null) {
              const strVal = String(rawVal);
              const formatted =
                CSS_LENGTH_ZERO_PROPS.has(key) && strVal.trim() === "0" ? "0px" : strVal;
              parts.push(`${key}: ${formatted};`);
            }
          }
          return parts.join(" ");
        },
      });
    }
    if (typeof styleProto.setProperty === "function") {
      const origSetProperty = styleProto.setProperty;
      patchProperty(styleProto, "setProperty", {
        writable: true,
        enumerable: false,
        configurable: true,
        value(this: AnyRecord, name: string, value: unknown) {
          if (value === "" || value === null || value === undefined) {
            this.removeProperty(name);
            return;
          }
          origSetProperty.call(this, name, value);
        },
      });
    }
  }

  const attrInsertionOrder = new WeakMap<object, string[]>();
  const ensureAttrOrderInit = (el: AnyRecord): string[] => {
    let order = attrInsertionOrder.get(el);
    if (!order) {
      order = Array.from(el.getAttributeNames?.() ?? []);
      attrInsertionOrder.set(el, order);
    }
    return order;
  };
  const recordAttrAdded = (el: AnyRecord, name: string) => {
    const order = ensureAttrOrderInit(el);
    if (!order.includes(name)) {
      order.push(name);
    }
  };
  const recordAttrRemoved = (el: AnyRecord, name: string) => {
    const order = attrInsertionOrder.get(el);
    if (!order) return;
    const idx = order.indexOf(name);
    if (idx >= 0) order.splice(idx, 1);
  };

  const escapeHtmlAttr = (value: unknown): string =>
    String(value).replace(/&/g, "&amp;").replace(/\u00a0/g, "&nbsp;").replace(/"/g, "&quot;");
  const escapeHtmlText = (value: unknown): string =>
    String(value)
      .replace(/&/g, "&amp;")
      .replace(/\u00a0/g, "&nbsp;")
      .replace(/</g, "&lt;")
      .replace(/>/g, "&gt;");
  const isHtmlDocumentNode = (node: AnyRecord | null | undefined): boolean => {
    const owner = node?.nodeType === 9 ? node : node?.ownerDocument;
    return Boolean(owner && doc && (owner === doc || owner.constructor === doc.constructor));
  };

  if (dom.Attr?.prototype && typeof dom.Attr.prototype.toString === "function") {
    const origAttrToString = dom.Attr.prototype.toString;
    patchProperty(dom.Attr.prototype, "toString", {
      writable: true,
      enumerable: false,
      configurable: true,
      value(this: AnyRecord) {
        if (!isHtmlDocumentNode(this)) {
          return origAttrToString.call(this);
        }
        return `${this.name}="${escapeHtmlAttr(this.value)}"`;
      },
    });
  }

  const HTML_VOID_ELEMENTS = new Set([
    "area", "base", "br", "col", "embed", "hr", "img", "input",
    "keygen", "link", "menuitem", "meta", "param", "source", "track", "wbr",
  ]);
  const HTML_RAW_TEXT_ELEMENTS = new Set(["script", "style"]);

  if (dom.Text?.prototype && typeof dom.Text.prototype.toString === "function") {
    const origTextToString = dom.Text.prototype.toString;
    patchProperty(dom.Text.prototype, "toString", {
      writable: true,
      enumerable: false,
      configurable: true,
      value(this: AnyRecord) {
        if (!isHtmlDocumentNode(this)) {
          return origTextToString.call(this);
        }
        return escapeHtmlText(this.nodeValue ?? this.data ?? "");
      },
    });
  }

  if (dom.Element?.prototype) {
    const elProto = dom.Element.prototype;
    const origSetAttribute = elProto.setAttribute;
    const origSetAttributeNode = elProto.setAttributeNode;
    const origRemoveAttribute = elProto.removeAttribute;
    const origRemoveAttributeNode = elProto.removeAttributeNode;
    const origCloneNode = elProto.cloneNode;
    const origElementToString = elProto.toString;
    const classNameDesc = Object.getOwnPropertyDescriptor(elProto, "className");

    if (typeof origSetAttribute === "function") {
      patchProperty(elProto, "setAttribute", {
        writable: true,
        enumerable: false,
        configurable: true,
        value(this: AnyRecord, name: string, value: unknown) {
          recordAttrAdded(this, String(name));
          return origSetAttribute.call(this, name, value);
        },
      });
    }
    if (typeof origSetAttributeNode === "function") {
      patchProperty(elProto, "setAttributeNode", {
        writable: true,
        enumerable: false,
        configurable: true,
        value(this: AnyRecord, attribute: AnyRecord) {
          if (attribute?.name) recordAttrAdded(this, String(attribute.name));
          return origSetAttributeNode.call(this, attribute);
        },
      });
    }
    if (typeof origRemoveAttribute === "function") {
      patchProperty(elProto, "removeAttribute", {
        writable: true,
        enumerable: false,
        configurable: true,
        value(this: AnyRecord, name: string) {
          recordAttrRemoved(this, String(name));
          return origRemoveAttribute.call(this, name);
        },
      });
    }
    if (typeof origRemoveAttributeNode === "function") {
      patchProperty(elProto, "removeAttributeNode", {
        writable: true,
        enumerable: false,
        configurable: true,
        value(this: AnyRecord, attribute: AnyRecord) {
          if (attribute?.name) recordAttrRemoved(this, String(attribute.name));
          return origRemoveAttributeNode.call(this, attribute);
        },
      });
    }
    if (classNameDesc && typeof classNameDesc.set === "function") {
      const origClassNameSet = classNameDesc.set;
      patchProperty(elProto, "className", {
        configurable: true,
        enumerable: classNameDesc.enumerable ?? false,
        get(this: AnyRecord) {
          const attr = this.getAttributeNode?.("class");
          return attr ? String(attr.value) : "";
        },
        set(this: AnyRecord, value: unknown) {
          const strVal = String(value);
          recordAttrAdded(this, "class");
          origClassNameSet.call(this, strVal);
          const attr = this.getAttributeNode?.("class");
          if (attr && attr.value !== strVal) {
            attr.value = strVal;
          }
        },
      });
    }
    if (dom.SVGElement?.prototype) {
      const svgClassDesc = Object.getOwnPropertyDescriptor(dom.SVGElement.prototype, "className");
      if (svgClassDesc && typeof svgClassDesc.get === "function" && typeof svgClassDesc.set === "function") {
        const origSvgClassSet = svgClassDesc.set;
        patchProperty(dom.SVGElement.prototype, "className", {
          configurable: true,
          enumerable: svgClassDesc.enumerable ?? false,
          get: svgClassDesc.get,
          set(this: AnyRecord, value: unknown) {
            recordAttrAdded(this, "class");
            origSvgClassSet.call(this, value);
          },
        });
      }
    }
    if (typeof origCloneNode === "function") {
      patchProperty(elProto, "cloneNode", {
        writable: true,
        enumerable: false,
        configurable: true,
        value(this: AnyRecord, deep: boolean = false) {
          const cloned = origCloneNode.call(this, deep);
          const order = attrInsertionOrder.get(this);
          if (cloned && order) {
            attrInsertionOrder.set(cloned, order.slice());
          }
          return cloned;
        },
      });
    }

    const serializeElementHTML = (el: AnyRecord): string => {
      const tag = String(el.localName || el.tagName || "");
      const rawAttrs: AnyRecord[] = Array.from(el.attributes || []);
      const order = attrInsertionOrder.get(el);
      let attrs = rawAttrs;
      if (order && order.length > 0 && rawAttrs.length > 1) {
        const indexMap = new Map<string, number>();
        order.forEach((name, idx) => indexMap.set(name, idx));
        attrs = rawAttrs
          .map((attr, origIdx) => ({
            attr,
            rank: indexMap.has(attr.name) ? (indexMap.get(attr.name) as number) : order.length + origIdx,
          }))
          .sort((a, b) => a.rank - b.rank)
          .map((entry) => entry.attr);
      }
      let attrStr = "";
      for (const attr of attrs) {
        attrStr += ` ${attr.name}="${escapeHtmlAttr(attr.value)}"`;
      }
      const isForeign = "ownerSVGElement" in el || "ownerMathMLElement" in el;
      const tagLower = tag.toLowerCase();
      if (!isForeign && HTML_VOID_ELEMENTS.has(tagLower)) {
        return `<${tag}${attrStr}>`;
      }
      if (!isForeign && HTML_RAW_TEXT_ELEMENTS.has(tagLower)) {
        return `<${tag}${attrStr}>${el.textContent ?? ""}</${tag}>`;
      }
      let childrenHtml = "";
      const children: AnyRecord[] = Array.from(el.childNodes || []);
      for (const child of children) {
        const nt = child.nodeType;
        if (nt === 1) {
          if (child.toString !== patchedElementToString) {
            childrenHtml += child.toString();
          } else {
            childrenHtml += serializeElementHTML(child);
          }
        } else if (nt === 3) {
          childrenHtml += escapeHtmlText(child.nodeValue ?? child.data ?? "");
        } else {
          childrenHtml += String(child);
        }
      }
      return `<${tag}${attrStr}>${childrenHtml}</${tag}>`;
    };

    const patchedElementToString = function (this: AnyRecord) {
      if (!isHtmlDocumentNode(this)) {
        return origElementToString.call(this);
      }
      return serializeElementHTML(this);
    };

    patchProperty(elProto, "toString", {
      writable: true,
      enumerable: false,
      configurable: true,
      value: patchedElementToString,
    });

    const textElementProto = dom.HTMLStyleElement?.prototype
      ? Object.getPrototypeOf(dom.HTMLStyleElement.prototype)
      : null;
    if (textElementProto && textElementProto !== elProto && textElementProto !== dom.HTMLElement?.prototype) {
      patchProperty(textElementProto, "toString", {
        writable: true,
        enumerable: false,
        configurable: true,
        value: patchedElementToString,
      });
    }
  }

  // Ensure window / document cross-links
  try {
    if (doc && !doc.defaultView) doc.defaultView = win;
    if (doc) {
      try {
        const urlDesc = Object.getOwnPropertyDescriptor(doc, "URL");
        if (!urlDesc || urlDesc.configurable) {
          Object.defineProperty(doc, "URL", {
            get() {
              return currentURL.href;
            },
            configurable: true,
          });
        }
      } catch {}
      try {
        const locDesc = Object.getOwnPropertyDescriptor(doc, "location");
        if (!locDesc || locDesc.configurable) {
          Object.defineProperty(doc, "location", {
            get() {
              return locationImpl;
            },
            set(v: string) {
              locationImpl.href = v;
            },
            configurable: true,
          });
        }
      } catch {}
    }
    if (win) {
      if (!win.window) win.window = win;
      if (!win.self) win.self = win;
      if (!win.document) win.document = doc;
      if (!win.navigator) win.navigator = navigatorObj;
      try { win.addEventListener = winAddEventListener; } catch {}
      try { win.removeEventListener = winRemoveEventListener; } catch {}
      try { win.dispatchEvent = winDispatchEvent; } catch {}
      try { win.Storage = StorageImpl; } catch {}
      try { win.localStorage = localStorageImpl; } catch {}
      try { win.sessionStorage = sessionStorageImpl; } catch {}
      try {
        const winLocDesc = Object.getOwnPropertyDescriptor(win, "location");
        if (!winLocDesc || winLocDesc.configurable) {
          Object.defineProperty(win, "location", {
            get() {
              return locationImpl;
            },
            set(v: string) {
              locationImpl.href = v;
            },
            configurable: true,
          });
        } else if (winLocDesc.writable) {
          win.location = locationImpl;
        }
      } catch {}
      try {
        const winHistDesc = Object.getOwnPropertyDescriptor(win, "history");
        if (!win.history || !winHistDesc || winHistDesc.configurable || winHistDesc.writable) {
          win.history = historyImpl;
        }
      } catch {}
      if (!win.PopStateEvent) win.PopStateEvent = BasePopStateEvent;
      if (!win.MouseEvent) win.MouseEvent = ShimMouseEvent;
      if (!win.KeyboardEvent) win.KeyboardEvent = ShimKeyboardEvent;
      if (!win.FocusEvent) win.FocusEvent = ShimFocusEvent;
      if (!win.InputEvent) win.InputEvent = ShimInputEvent;
      if (!win.PointerEvent) win.PointerEvent = ShimPointerEvent;
      if (!win.UIEvent) win.UIEvent = ShimUIEvent;
      if (!win.MutationObserver) win.MutationObserver = MutationObserverImpl;
      if (!win.getComputedStyle) win.getComputedStyle = getComputedStyleImpl;
      if (!win.requestAnimationFrame) win.requestAnimationFrame = rafImpl;
      if (!win.cancelAnimationFrame) win.cancelAnimationFrame = cafImpl;
      if (!win.Range) win.Range = RangeImpl;
      if (!win.NodeFilter) win.NodeFilter = NodeFilterImpl;
    }
  } catch {
    // Ignore non-writable properties on Proxy window objects.
  }

  const globalsToInstall: Record<string, unknown> = {
    window: win,
    self: win,
    document: doc,
    navigator: navigatorObj,
    Storage: StorageImpl,
    localStorage: localStorageImpl,
    sessionStorage: sessionStorageImpl,
    history: historyImpl,
    addEventListener: winAddEventListener,
    removeEventListener: winRemoveEventListener,
    dispatchEvent: winDispatchEvent,
    HTMLElement: dom.HTMLElement,
    Element: dom.Element,
    Node: dom.Node,
    Text: dom.Text,
    DocumentFragment: dom.DocumentFragment,
    Document: dom.Document,
    Event: BaseEvent,
    CustomEvent: BaseCustomEvent,
    PopStateEvent: BasePopStateEvent,
    UIEvent: dom.UIEvent || ShimUIEvent,
    MouseEvent: dom.MouseEvent || ShimMouseEvent,
    KeyboardEvent: dom.KeyboardEvent || ShimKeyboardEvent,
    FocusEvent: dom.FocusEvent || ShimFocusEvent,
    InputEvent: dom.InputEvent || ShimInputEvent,
    PointerEvent: dom.PointerEvent || ShimPointerEvent,
    MutationObserver: MutationObserverImpl,
    getComputedStyle: getComputedStyleImpl,
    requestAnimationFrame: rafImpl,
    cancelAnimationFrame: cafImpl,
    Range: RangeImpl,
    NodeFilter: NodeFilterImpl,
    DOMParser: dom.DOMParser,
    XMLSerializer: dom.XMLSerializer,
    HTMLInputElement: dom.HTMLInputElement || dom.HTMLElement,
    HTMLButtonElement: dom.HTMLButtonElement || dom.HTMLElement,
    HTMLFormElement: dom.HTMLFormElement || dom.HTMLElement,
    HTMLDivElement: dom.HTMLDivElement || dom.HTMLElement,
    HTMLSpanElement: dom.HTMLSpanElement || dom.HTMLElement,
    HTMLAnchorElement: dom.HTMLAnchorElement || dom.HTMLElement,
    HTMLTextAreaElement: dom.HTMLTextAreaElement || dom.HTMLElement,
    HTMLSelectElement: dom.HTMLSelectElement || dom.HTMLElement,
    SVGElement: dom.SVGElement || dom.Element,
  };

  type SavedGlobalEntry =
    | { mode: "descriptor"; descriptor: PropertyDescriptor | undefined }
    | { mode: "value"; value: unknown };

  const previousEntries = new Map<string, SavedGlobalEntry>();
  for (const [key, value] of Object.entries(globalsToInstall)) {
    if (value === undefined) continue;
    const prevDesc = Object.getOwnPropertyDescriptor(g, key);
    if (!prevDesc || prevDesc.configurable) {
      previousEntries.set(key, { mode: "descriptor", descriptor: prevDesc });
      Object.defineProperty(g, key, {
        value,
        writable: true,
        enumerable: false,
        configurable: true,
      });
    } else if (prevDesc.writable || typeof prevDesc.set === "function") {
      previousEntries.set(key, { mode: "value", value: g[key] });
      g[key] = value;
    }
  }

  const prevGlobalLocationDesc = Object.getOwnPropertyDescriptor(g, "location");
  if (!prevGlobalLocationDesc || prevGlobalLocationDesc.configurable) {
    previousEntries.set("location", { mode: "descriptor", descriptor: prevGlobalLocationDesc });
    Object.defineProperty(g, "location", {
      get() {
        return locationImpl;
      },
      set(v: string) {
        locationImpl.href = v;
      },
      enumerable: false,
      configurable: true,
    });
  } else if (prevGlobalLocationDesc.writable || typeof prevGlobalLocationDesc.set === "function") {
    previousEntries.set("location", { mode: "value", value: g.location });
    g.location = locationImpl;
  }

  let tornDown = false;
  const handle = {
    requestedKind: normalizedKind,
    kind: "linkedom",
    window: win,
    document: doc,
    teardown() {
      if (tornDown) return;
      tornDown = true;
      winListeners.clear();
      for (let i = prototypePatches.length - 1; i >= 0; i--) {
        const { target, key, descriptor } = prototypePatches[i];
        try {
          if (descriptor) {
            Object.defineProperty(target, key, descriptor);
          } else {
            delete (target as AnyRecord)[key];
          }
        } catch {}
      }
      prototypePatches.length = 0;
      for (const [key, saved] of previousEntries.entries()) {
        if (saved.mode === "descriptor") {
          if (saved.descriptor) {
            Object.defineProperty(g, key, saved.descriptor);
          } else {
            delete g[key];
          }
        } else {
          g[key] = saved.value;
        }
      }
      previousEntries.clear();
      if (g.__vibearborDOMEnv === handle) {
        delete g.__vibearborDOMEnv;
      }
    },
  };

  g.__vibearborDOMEnv = handle;
  return handle;
}

(globalThis as AnyRecord).__vibearborTestRuntime = {
  chai,
  expect: chai.expect,
  prettyFormat,
  createFakeTimers,
  installDOMEnvironment,
};
