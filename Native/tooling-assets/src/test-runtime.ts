import "./jsc-prereqs";
import * as chai from "chai";
import { format as rawPrettyFormat, plugins as prettyFormatPlugins } from "pretty-format";
import FakeTimers from "@sinonjs/fake-timers";
import { parseHTML } from "linkedom";

type AnyRecord = Record<string, any>;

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

function installDOMEnvironment(kind: string = "linkedom") {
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

  // Ensure window / document cross-links
  try {
    if (doc && !doc.defaultView) doc.defaultView = win;
    if (win) {
      if (!win.window) win.window = win;
      if (!win.self) win.self = win;
      if (!win.document) win.document = doc;
      if (!win.navigator) win.navigator = navigatorObj;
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
    HTMLElement: dom.HTMLElement,
    Element: dom.Element,
    Node: dom.Node,
    Text: dom.Text,
    DocumentFragment: dom.DocumentFragment,
    Document: dom.Document,
    Event: BaseEvent,
    CustomEvent: BaseCustomEvent,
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

  let tornDown = false;
  const handle = {
    requestedKind: normalizedKind,
    kind: "linkedom",
    window: win,
    document: doc,
    teardown() {
      if (tornDown) return;
      tornDown = true;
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
