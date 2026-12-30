import { Intl as TemporalIntl, Temporal, toTemporalInstant } from "temporal-polyfill";

type GlobalWithPolyfills = typeof globalThis & {
  Temporal?: unknown;
};

const g = globalThis as GlobalWithPolyfills;

function defineMethod(
  target: object,
  key: string | symbol,
  fn: (...args: any[]) => any
): void {
  Object.defineProperty(target, key, {
    value: fn,
    writable: true,
    enumerable: false,
    configurable: true,
  });
}

// 1. Temporal (installed only if missing)
if (typeof g.Temporal === "undefined") {
  Object.defineProperty(g, "Temporal", {
    value: Temporal,
    writable: true,
    enumerable: false,
    configurable: true,
  });
  if (typeof Date.prototype.toTemporalInstant !== "function") {
    defineMethod(Date.prototype, "toTemporalInstant", toTemporalInstant);
  }
  if (typeof Intl !== "undefined" && TemporalIntl?.DateTimeFormat) {
    try {
      Object.defineProperty(Intl, "DateTimeFormat", {
        value: TemporalIntl.DateTimeFormat,
        writable: true,
        enumerable: false,
        configurable: true,
      });
    } catch {
      // Ignore if Intl.DateTimeFormat is non-configurable in host environment.
    }
  }
}

// 2. Map.prototype.getOrInsert / getOrInsertComputed
if (typeof Map.prototype.getOrInsert !== "function") {
  defineMethod(Map.prototype, "getOrInsert", function getOrInsert<K, V>(
    this: Map<K, V>,
    key: K,
    defaultValue: V
  ): V {
    if (!(this instanceof Map)) {
      throw new TypeError("Method Map.prototype.getOrInsert called on incompatible receiver");
    }
    if (this.has(key)) {
      return this.get(key) as V;
    }
    this.set(key, defaultValue);
    return defaultValue;
  });
}

if (typeof Map.prototype.getOrInsertComputed !== "function") {
  defineMethod(Map.prototype, "getOrInsertComputed", function getOrInsertComputed<K, V>(
    this: Map<K, V>,
    key: K,
    callbackfn: (key: K) => V
  ): V {
    if (!(this instanceof Map)) {
      throw new TypeError("Method Map.prototype.getOrInsertComputed called on incompatible receiver");
    }
    if (typeof callbackfn !== "function") {
      throw new TypeError("Map.prototype.getOrInsertComputed callback must be a function");
    }
    if (this.has(key)) {
      return this.get(key) as V;
    }
    const value = callbackfn(key);
    this.set(key, value);
    return value;
  });
}

// 3. WeakMap.prototype.getOrInsert / getOrInsertComputed
if (typeof WeakMap.prototype.getOrInsert !== "function") {
  defineMethod(WeakMap.prototype, "getOrInsert", function getOrInsert<K extends WeakKey, V>(
    this: WeakMap<K, V>,
    key: K,
    defaultValue: V
  ): V {
    if (!(this instanceof WeakMap)) {
      throw new TypeError("Method WeakMap.prototype.getOrInsert called on incompatible receiver");
    }
    if (this.has(key)) {
      return this.get(key) as V;
    }
    this.set(key, defaultValue);
    return defaultValue;
  });
}

if (typeof WeakMap.prototype.getOrInsertComputed !== "function") {
  defineMethod(WeakMap.prototype, "getOrInsertComputed", function getOrInsertComputed<K extends WeakKey, V>(
    this: WeakMap<K, V>,
    key: K,
    callbackfn: (key: K) => V
  ): V {
    if (!(this instanceof WeakMap)) {
      throw new TypeError("Method WeakMap.prototype.getOrInsertComputed called on incompatible receiver");
    }
    if (typeof callbackfn !== "function") {
      throw new TypeError("WeakMap.prototype.getOrInsertComputed callback must be a function");
    }
    if (this.has(key)) {
      return this.get(key) as V;
    }
    const value = callbackfn(key);
    this.set(key, value);
    return value;
  });
}

// 4. Iterator.from / Iterator.concat
if (typeof (g as any).Iterator === "undefined") {
  const IteratorCtor = function Iterator() {
    if (new.target === IteratorCtor) {
      throw new TypeError("Abstract class Iterator not directly constructable");
    }
  } as unknown as {
    new (): IterableIterator<unknown>;
    prototype: Record<string | symbol, unknown>;
    from?: (obj: unknown) => Iterator<unknown>;
    concat?: (...items: unknown[]) => Iterator<unknown>;
  };

  const iterProto = Object.getPrototypeOf(Object.getPrototypeOf([][Symbol.iterator]()));
  if (iterProto && typeof iterProto === "object") {
    IteratorCtor.prototype = iterProto;
  }
  Object.defineProperty(g, "Iterator", {
    value: IteratorCtor,
    writable: true,
    enumerable: false,
    configurable: true,
  });
}

const IteratorObj = (g as any).Iterator as {
  prototype: object;
  from?: (obj: unknown) => Iterator<unknown>;
  concat?: (...items: unknown[]) => Iterator<unknown>;
};

if (typeof IteratorObj.from !== "function") {
  defineMethod(IteratorObj, "from", function from(obj: any): Iterator<unknown> {
    if (obj == null || (typeof obj !== "object" && typeof obj !== "string")) {
      throw new TypeError("Iterator.from requires an object or string");
    }
    const iterMethod = obj[Symbol.iterator];
    if (typeof iterMethod === "function") {
      const iter = iterMethod.call(obj);
      if (iter && typeof iter.next === "function") {
        return iter;
      }
      throw new TypeError("Iterator.from: [Symbol.iterator]() did not return an iterator");
    }
    if (typeof obj.next === "function") {
      return {
        next() {
          return obj.next();
        },
        return(value?: unknown) {
          if (typeof obj.return === "function") {
            return obj.return(value);
          }
          return { value: undefined, done: true };
        },
        [Symbol.iterator]() {
          return this;
        },
      } as IterableIterator<unknown>;
    }
    throw new TypeError("Iterator.from: argument is not iterable or an iterator");
  });
}

if (typeof IteratorObj.concat !== "function") {
  defineMethod(IteratorObj, "concat", function concat(...items: unknown[]): IterableIterator<unknown> {
    const iterables: Array<{ iterable: unknown; method: () => Iterator<unknown> }> = [];
    for (let i = 0; i < items.length; i++) {
      const item = items[i];
      if (item === null || (typeof item !== "object" && typeof item !== "function")) {
        throw new TypeError("Iterator.concat requires iterable objects");
      }
      const method = (item as Record<symbol, unknown>)[Symbol.iterator];
      if (typeof method !== "function") {
        throw new TypeError("Iterator.concat argument is not iterable");
      }
      iterables.push({
        iterable: item,
        method: method as () => Iterator<unknown>,
      });
    }

    let index = 0;
    let currentIter: Iterator<unknown> | null = null;
    let closed = false;

    const result: IterableIterator<unknown> = {
      next(): IteratorResult<unknown> {
        if (closed) {
          return { value: undefined, done: true };
        }
        while (index < iterables.length) {
          if (!currentIter) {
            const entry = iterables[index];
            const opened = entry.method.call(entry.iterable);
            if (!opened || typeof opened.next !== "function") {
              throw new TypeError("Iterator.concat: [Symbol.iterator]() did not return an iterator");
            }
            currentIter = opened;
          }
          const step = currentIter.next();
          if (!step.done) {
            return step;
          }
          currentIter = null;
          index++;
        }
        closed = true;
        return { value: undefined, done: true };
      },
      return(value?: unknown): IteratorResult<unknown> {
        closed = true;
        if (currentIter && typeof currentIter.return === "function") {
          const ret = currentIter.return(value);
          currentIter = null;
          return ret;
        }
        currentIter = null;
        return { value, done: true };
      },
      [Symbol.iterator]() {
        return this;
      },
    };
    return result;
  });
}

// 5. Array.fromAsync
if (typeof (Array as any).fromAsync !== "function") {
  defineMethod(Array, "fromAsync", async function fromAsync(
    this: any,
    asyncItems: any,
    mapfn?: (value: any, index: number) => any,
    thisArg?: unknown
  ): Promise<any[]> {
    if (asyncItems == null) {
      throw new TypeError("Cannot convert undefined or null to object");
    }
    if (mapfn !== undefined && typeof mapfn !== "function") {
      throw new TypeError("Array.fromAsync: when provided, the second argument must be a function");
    }

    const out: any[] = typeof this === "function" && this !== Array ? new this() : [];
    const asyncIterMethod = asyncItems[Symbol.asyncIterator];
    const syncIterMethod = asyncItems[Symbol.iterator];

    if (typeof asyncIterMethod === "function") {
      const iter = asyncIterMethod.call(asyncItems);
      let idx = 0;
      while (true) {
        const step = await iter.next();
        if (step.done) break;
        const val = mapfn ? await mapfn.call(thisArg, step.value, idx) : step.value;
        out[idx] = val;
        idx++;
      }
      out.length = idx;
      return out;
    }

    if (typeof syncIterMethod === "function") {
      const iter = syncIterMethod.call(asyncItems);
      let idx = 0;
      while (true) {
        const step = iter.next();
        if (step.done) break;
        const awaited = await step.value;
        const val = mapfn ? await mapfn.call(thisArg, awaited, idx) : awaited;
        out[idx] = val;
        idx++;
      }
      out.length = idx;
      return out;
    }

    const len = Number(asyncItems.length) || 0;
    const safeLen = len > 0 ? Math.floor(len) : 0;
    for (let idx = 0; idx < safeLen; idx++) {
      const awaited = await asyncItems[idx];
      const val = mapfn ? await mapfn.call(thisArg, awaited, idx) : awaited;
      out[idx] = val;
    }
    out.length = safeLen;
    return out;
  });
}

// 6. Promise.try
if (typeof (Promise as any).try !== "function") {
  defineMethod(Promise, "try", function promiseTry(
    this: PromiseConstructor,
    callbackfn: (...args: any[]) => any,
    ...args: any[]
  ): Promise<unknown> {
    const Ctor = typeof this === "function" ? this : Promise;
    return new Ctor((resolve, reject) => {
      try {
        resolve(callbackfn(...args));
      } catch (err) {
        reject(err);
      }
    });
  });
}

// 7. Error.isError
if (typeof (Error as any).isError !== "function") {
  defineMethod(Error, "isError", function isError(arg: unknown): boolean {
    if (arg === null || typeof arg !== "object") {
      return false;
    }
    if (arg instanceof Error) {
      return true;
    }
    const tag = Object.prototype.toString.call(arg);
    if (tag === "[object Error]" || tag === "[object DOMException]") {
      const hasCustomTag = Object.prototype.hasOwnProperty.call(arg, Symbol.toStringTag);
      return !hasCustomTag;
    }
    return false;
  });
}

// 8. RegExp.escape
if (typeof (RegExp as any).escape !== "function") {
  const SYNTAX_CHARS = new Set("^$\\.*+?()[]{}|/");
  const CONTROL_ESCAPES: Record<number, string> = {
    0x09: "\\t",
    0x0a: "\\n",
    0x0b: "\\v",
    0x0c: "\\f",
    0x0d: "\\r",
  };
  const OTHER_PUNCTUATORS = new Set(",-=<>#&!%:;@~'\"`");
  const WHITE_SPACE_REGEX = /[\s\uFEFF\xA0]/;

  defineMethod(RegExp, "escape", function escapeRegExp(str: unknown): string {
    if (typeof str !== "string") {
      throw new TypeError("RegExp.escape requires a string argument");
    }
    let out = "";
    for (let i = 0; i < str.length; i++) {
      const ch = str[i];
      const code = str.charCodeAt(i);
      if (
        i === 0 &&
        ((code >= 0x30 && code <= 0x39) ||
          (code >= 0x41 && code <= 0x5a) ||
          (code >= 0x61 && code <= 0x7a))
      ) {
        out += "\\x" + code.toString(16).padStart(2, "0");
      } else if (SYNTAX_CHARS.has(ch)) {
        out += "\\" + ch;
      } else if (CONTROL_ESCAPES[code]) {
        out += CONTROL_ESCAPES[code];
      } else if (OTHER_PUNCTUATORS.has(ch) || WHITE_SPACE_REGEX.test(ch)) {
        if (code < 0x100) {
          out += "\\x" + code.toString(16).padStart(2, "0");
        } else {
          out += "\\u" + code.toString(16).padStart(4, "0");
        }
      } else if (code >= 0xd800 && code <= 0xdfff) {
        const nextCode = i + 1 < str.length ? str.charCodeAt(i + 1) : 0;
        if (code <= 0xdbff && nextCode >= 0xdc00 && nextCode <= 0xdfff) {
          out += ch + str[i + 1];
          i++;
        } else {
          out += "\\u" + code.toString(16).padStart(4, "0");
        }
      } else {
        out += ch;
      }
    }
    return out;
  });
}

// 9. Set.prototype ES2025 methods
interface SetLike<T> {
  size: number;
  has(value: T): boolean;
  keys(): Iterator<T>;
}

function getSetRecord<T>(other: unknown): SetLike<T> {
  if (other === null || typeof other !== "object") {
    throw new TypeError("Argument must be an object");
  }
  const rawSize = Number((other as any).size);
  if (Number.isNaN(rawSize) || rawSize < 0) {
    throw new TypeError("Invalid Set-like size");
  }
  const has = (other as any).has;
  const keys = (other as any).keys;
  if (typeof has !== "function" || typeof keys !== "function") {
    throw new TypeError("Argument is not a valid Set-like object");
  }
  return {
    size: rawSize,
    has: (v: T) => Boolean(has.call(other, v)),
    keys: () => keys.call(other),
  };
}

function ensureSetReceiver<T>(receiver: unknown): Set<T> {
  if (!(receiver instanceof Set)) {
    throw new TypeError("Set method called on incompatible receiver");
  }
  return receiver;
}

if (typeof Set.prototype.union !== "function") {
  defineMethod(Set.prototype, "union", function union<T>(this: Set<T>, other: SetLike<T>): Set<T> {
    const self = ensureSetReceiver<T>(this);
    const rec = getSetRecord<T>(other);
    const out = new Set<T>(self);
    const iter = rec.keys();
    while (true) {
      const step = iter.next();
      if (step.done) break;
      out.add(step.value);
    }
    return out;
  });
}

if (typeof Set.prototype.intersection !== "function") {
  defineMethod(Set.prototype, "intersection", function intersection<T>(
    this: Set<T>,
    other: SetLike<T>
  ): Set<T> {
    const self = ensureSetReceiver<T>(this);
    const rec = getSetRecord<T>(other);
    const out = new Set<T>();
    if (self.size <= rec.size) {
      self.forEach((v) => {
        if (rec.has(v)) out.add(v);
      });
    } else {
      const iter = rec.keys();
      while (true) {
        const step = iter.next();
        if (step.done) break;
        if (self.has(step.value)) out.add(step.value);
      }
    }
    return out;
  });
}

if (typeof Set.prototype.difference !== "function") {
  defineMethod(Set.prototype, "difference", function difference<T>(
    this: Set<T>,
    other: SetLike<T>
  ): Set<T> {
    const self = ensureSetReceiver<T>(this);
    const rec = getSetRecord<T>(other);
    const out = new Set<T>(self);
    if (self.size <= rec.size) {
      out.forEach((v) => {
        if (rec.has(v)) out.delete(v);
      });
    } else {
      const iter = rec.keys();
      while (true) {
        const step = iter.next();
        if (step.done) break;
        out.delete(step.value);
      }
    }
    return out;
  });
}

if (typeof Set.prototype.symmetricDifference !== "function") {
  defineMethod(Set.prototype, "symmetricDifference", function symmetricDifference<T>(
    this: Set<T>,
    other: SetLike<T>
  ): Set<T> {
    const self = ensureSetReceiver<T>(this);
    const rec = getSetRecord<T>(other);
    const out = new Set<T>(self);
    const iter = rec.keys();
    while (true) {
      const step = iter.next();
      if (step.done) break;
      if (self.has(step.value)) {
        out.delete(step.value);
      } else {
        out.add(step.value);
      }
    }
    return out;
  });
}

if (typeof Set.prototype.isSubsetOf !== "function") {
  defineMethod(Set.prototype, "isSubsetOf", function isSubsetOf<T>(
    this: Set<T>,
    other: SetLike<T>
  ): boolean {
    const self = ensureSetReceiver<T>(this);
    const rec = getSetRecord<T>(other);
    if (self.size > rec.size) return false;
    for (const v of self) {
      if (!rec.has(v)) return false;
    }
    return true;
  });
}

if (typeof Set.prototype.isSupersetOf !== "function") {
  defineMethod(Set.prototype, "isSupersetOf", function isSupersetOf<T>(
    this: Set<T>,
    other: SetLike<T>
  ): boolean {
    const self = ensureSetReceiver<T>(this);
    const rec = getSetRecord<T>(other);
    if (self.size < rec.size) return false;
    const iter = rec.keys();
    while (true) {
      const step = iter.next();
      if (step.done) break;
      if (!self.has(step.value)) return false;
    }
    return true;
  });
}

if (typeof Set.prototype.isDisjointFrom !== "function") {
  defineMethod(Set.prototype, "isDisjointFrom", function isDisjointFrom<T>(
    this: Set<T>,
    other: SetLike<T>
  ): boolean {
    const self = ensureSetReceiver<T>(this);
    const rec = getSetRecord<T>(other);
    if (self.size <= rec.size) {
      for (const v of self) {
        if (rec.has(v)) return false;
      }
    } else {
      const iter = rec.keys();
      while (true) {
        const step = iter.next();
        if (step.done) break;
        if (self.has(step.value)) return false;
      }
    }
    return true;
  });
}

// 10. V8-compatible Error.captureStackTrace / Error.prepareStackTrace / CallSite
if (!(Error as any).__vaV8PrepareStackTraceWrapped) {
  Object.defineProperty(Error, "__vaV8PrepareStackTraceWrapped", {
    value: true,
    writable: false,
    enumerable: false,
    configurable: true,
  });

  if (typeof (Error as any).stackTraceLimit === "undefined") {
    Object.defineProperty(Error, "stackTraceLimit", {
      value: 10,
      writable: true,
      enumerable: false,
      configurable: true,
    });
  }

  const origCaptureStackTrace =
    typeof (Error as any).captureStackTrace === "function"
      ? ((Error as any).captureStackTrace as (target: object, ctorOpt?: Function) => void)
      : null;

  interface ParsedFrame {
    fileName: string | null;
    functionName: string | null;
    lineNumber: number | null;
    columnNumber: number | null;
    typeName: string | null;
    methodName: string | null;
    evalOrigin: string | undefined;
    isToplevel: boolean;
    isEval: boolean;
    isNative: boolean;
    isConstructor: boolean;
    isAsync: boolean;
    rawLine: string;
  }

  class CallSite {
    private readonly _f: ParsedFrame;

    constructor(frame: ParsedFrame) {
      this._f = frame;
    }

    getFileName(): string | null {
      return this._f.fileName;
    }

    getScriptNameOrSourceURL(): string | null {
      return this._f.fileName;
    }

    getFunctionName(): string | null {
      return this._f.functionName;
    }

    getLineNumber(): number | null {
      return this._f.lineNumber;
    }

    getColumnNumber(): number | null {
      return this._f.columnNumber;
    }

    getTypeName(): string | null {
      return this._f.typeName;
    }

    getMethodName(): string | null {
      return this._f.methodName;
    }

    getThis(): undefined {
      return undefined;
    }

    getFunction(): undefined {
      return undefined;
    }

    getEvalOrigin(): string | undefined {
      return this._f.evalOrigin;
    }

    isToplevel(): boolean {
      return this._f.isToplevel;
    }

    isEval(): boolean {
      return this._f.isEval;
    }

    isNative(): boolean {
      return this._f.isNative;
    }

    isConstructor(): boolean {
      return this._f.isConstructor;
    }

    isAsync(): boolean {
      return this._f.isAsync;
    }

    isPromiseAll(): boolean {
      return false;
    }

    getPromiseIndex(): null {
      return null;
    }

    toString(): string {
      const f = this._f;
      let loc: string;
      if (f.isNative) {
        loc = "native";
      } else if (f.fileName) {
        loc = f.fileName;
        if (f.lineNumber !== null) {
          loc += ":" + f.lineNumber;
          if (f.columnNumber !== null) {
            loc += ":" + f.columnNumber;
          }
        }
      } else if (f.isEval) {
        loc = f.evalOrigin || "eval";
      } else {
        loc = "<anonymous>";
      }

      const prefix = (f.isAsync ? "async " : "") + (f.isConstructor ? "new " : "");
      if (f.functionName) {
        return prefix + f.functionName + " (" + loc + ")";
      }
      if (f.typeName && f.methodName) {
        return prefix + f.typeName + "." + f.methodName + " (" + loc + ")";
      }
      return prefix + loc;
    }
  }

  function resolveStackTraceLimit(): number {
    const raw = (Error as any).stackTraceLimit;
    if (raw === Infinity) return Infinity;
    const num = Number(raw);
    if (Number.isNaN(num) || num <= 0) return 0;
    if (!Number.isFinite(num)) return Infinity;
    return Math.floor(num);
  }

  function parseLocation(rawLoc: string): {
    fileName: string | null;
    lineNumber: number | null;
    columnNumber: number | null;
    isNative: boolean;
  } {
    const loc = rawLoc.trim();
    if (!loc || loc === "[native code]" || loc === "native") {
      return {
        fileName: null,
        lineNumber: null,
        columnNumber: null,
        isNative: loc === "[native code]" || loc === "native",
      };
    }
    if (loc === "<anonymous>") {
      return { fileName: null, lineNumber: null, columnNumber: null, isNative: false };
    }

    const lineColMatch = /^(.*):(\d+):(\d+)$/.exec(loc);
    if (lineColMatch) {
      return {
        fileName: lineColMatch[1] || null,
        lineNumber: Number(lineColMatch[2]),
        columnNumber: Number(lineColMatch[3]),
        isNative: false,
      };
    }

    const lineOnlyMatch = /^(.*):(\d+)$/.exec(loc);
    if (lineOnlyMatch && !/^[a-zA-Z][a-zA-Z0-9+.-]*:\/\/[^/]+$/.test(lineOnlyMatch[1])) {
      return {
        fileName: lineOnlyMatch[1] || null,
        lineNumber: Number(lineOnlyMatch[2]),
        columnNumber: null,
        isNative: false,
      };
    }

    return { fileName: loc, lineNumber: null, columnNumber: null, isNative: false };
  }

  function splitTypeAndMethod(rawName: string): {
    functionName: string | null;
    typeName: string | null;
    methodName: string | null;
  } {
    const aliasMatch = /\s+\[as\s+([^\]]+)\]$/.exec(rawName);
    const cleaned = rawName.replace(/\s+\[as\s+([^\]]+)\]$/, "").trim();
    if (!cleaned || cleaned === "<anonymous>") {
      return { functionName: null, typeName: null, methodName: null };
    }
    const dotIdx = cleaned.lastIndexOf(".");
    if (dotIdx > 0 && dotIdx < cleaned.length - 1 && !/\s/.test(cleaned) && !cleaned.includes("<")) {
      const typeName = cleaned.slice(0, dotIdx);
      const methodName = aliasMatch ? aliasMatch[1] : cleaned.slice(dotIdx + 1);
      return { functionName: cleaned, typeName, methodName };
    }
    return {
      functionName: cleaned,
      typeName: null,
      methodName: aliasMatch ? aliasMatch[1] : null,
    };
  }

  function looksLikeLocationPrefix(s: string): boolean {
    return (
      s.startsWith("file://") ||
      s.startsWith("http://") ||
      s.startsWith("https://") ||
      s.startsWith("/") ||
      s.startsWith("./") ||
      s.startsWith("../") ||
      s.startsWith("[") ||
      /^[a-zA-Z]:[\\/]/.test(s)
    );
  }

  function parseV8Frame(trimmed: string, rawLine: string): ParsedFrame {
    let rest = trimmed.slice(3).trim();
    let isAsync = false;
    if (rest.startsWith("async ")) {
      isAsync = true;
      rest = rest.slice(6).trim();
    }
    let isConstructor = false;
    if (rest.startsWith("new ")) {
      isConstructor = true;
      rest = rest.slice(4).trim();
    }

    let rawFn = "";
    let rawLoc = "";
    if (rest.endsWith(")")) {
      let depth = 0;
      let openIdx = -1;
      for (let i = rest.length - 1; i >= 0; i--) {
        const ch = rest[i];
        if (ch === ")") depth++;
        else if (ch === "(") {
          depth--;
          if (depth === 0) {
            openIdx = i;
            break;
          }
        }
      }
      if (openIdx > 0 && rest[openIdx - 1] === " ") {
        rawFn = rest.slice(0, openIdx).trim();
        rawLoc = rest.slice(openIdx + 1, -1).trim();
      } else {
        rawLoc = rest;
      }
    } else {
      rawLoc = rest;
    }

    let isEval = false;
    let evalOrigin: string | undefined = undefined;
    if (rawLoc.startsWith("eval at ")) {
      isEval = true;
      const lastComma = rawLoc.lastIndexOf(", ");
      if (lastComma > 0) {
        evalOrigin = rawLoc.slice(0, lastComma).trim();
        rawLoc = rawLoc.slice(lastComma + 2).trim();
      } else {
        evalOrigin = rawLoc;
        rawLoc = "";
      }
    }

    const loc = parseLocation(rawLoc);
    const names = splitTypeAndMethod(rawFn);
    const isToplevel = !isEval && !loc.isNative && !names.functionName && loc.fileName !== null;

    return {
      fileName: loc.fileName,
      functionName: names.functionName,
      lineNumber: loc.lineNumber,
      columnNumber: loc.columnNumber,
      typeName: names.typeName,
      methodName: names.methodName,
      evalOrigin,
      isToplevel,
      isEval,
      isNative: loc.isNative,
      isConstructor,
      isAsync,
      rawLine,
    };
  }

  function parseJSCFrame(trimmed: string, rawLine: string): ParsedFrame {
    let rawFn = "";
    let rawLoc = "";
    const atIdx = trimmed.indexOf("@");
    if (atIdx === 0) {
      rawLoc = trimmed.slice(1);
    } else if (atIdx > 0 && !looksLikeLocationPrefix(trimmed)) {
      rawFn = trimmed.slice(0, atIdx);
      rawLoc = trimmed.slice(atIdx + 1);
    } else {
      rawLoc = trimmed;
    }

    let isEval = false;
    let evalOrigin: string | undefined = undefined;
    if (rawLoc.startsWith("eval code@")) {
      isEval = true;
      evalOrigin = "eval code";
      rawLoc = rawLoc.slice("eval code@".length);
    }

    let isAsync = false;
    if (rawFn.startsWith("async ")) {
      isAsync = true;
      rawFn = rawFn.slice(6).trim();
    }
    let isConstructor = false;
    if (rawFn.startsWith("new ")) {
      isConstructor = true;
      rawFn = rawFn.slice(4).trim();
    }

    let isExplicitToplevel = false;
    let names: { functionName: string | null; typeName: string | null; methodName: string | null };
    if (rawFn === "eval code") {
      isEval = true;
      evalOrigin = rawLoc || "eval code";
      names = { functionName: null, typeName: null, methodName: null };
    } else if (rawFn === "global code" || rawFn === "module code") {
      isExplicitToplevel = true;
      names = { functionName: null, typeName: null, methodName: null };
    } else {
      names = splitTypeAndMethod(rawFn);
    }

    const loc = parseLocation(rawLoc);
    const isToplevel =
      isExplicitToplevel || (!isEval && !loc.isNative && !names.functionName && loc.fileName !== null);

    return {
      fileName: loc.fileName,
      functionName: names.functionName,
      lineNumber: loc.lineNumber,
      columnNumber: loc.columnNumber,
      typeName: names.typeName,
      methodName: names.methodName,
      evalOrigin,
      isToplevel,
      isEval,
      isNative: loc.isNative,
      isConstructor,
      isAsync,
      rawLine,
    };
  }

  function parseStackFrames(rawStack: string): ParsedFrame[] {
    if (!rawStack) return [];
    const lines = rawStack.split(/\r?\n/);
    const frames: ParsedFrame[] = [];
    const hasV8At = lines.some((l) => /^\s*at\s+/.test(l));
    for (let i = 0; i < lines.length; i++) {
      const rawLine = lines[i];
      const trimmed = rawLine.trim();
      if (!trimmed) continue;
      if (/^\s*at\s+/.test(rawLine)) {
        frames.push(parseV8Frame(trimmed, rawLine));
        continue;
      }
      if (hasV8At && frames.length === 0 && !trimmed.includes("@") && !trimmed.includes("[native code]")) {
        continue;
      }
      frames.push(parseJSCFrame(trimmed, rawLine));
    }
    return frames;
  }

  function matchesCtorName(frame: ParsedFrame, ctorName: string): boolean {
    if (!ctorName) return false;
    return (
      frame.functionName === ctorName ||
      frame.methodName === ctorName ||
      (frame.functionName !== null && frame.functionName.endsWith("." + ctorName))
    );
  }

  function __vaCaptureStackTrace(targetObject: object, constructorOpt?: Function): void {
    if (
      targetObject === null ||
      (typeof targetObject !== "object" && typeof targetObject !== "function")
    ) {
      throw new TypeError("invalid targetObject for Error.captureStackTrace");
    }

    const limit = resolveStackTraceLimit();
    const hasValidCtorOpt = typeof constructorOpt === "function";
    const probe: { stack?: unknown } = {};
    let capturedByNativeWithCtorOpt = false;

    if (origCaptureStackTrace) {
      try {
        origCaptureStackTrace.call(
          Error,
          probe,
          hasValidCtorOpt ? constructorOpt : __vaCaptureStackTrace
        );
        capturedByNativeWithCtorOpt = hasValidCtorOpt;
      } catch {
        probe.stack = new Error().stack;
      }
    } else {
      probe.stack = new Error().stack;
    }

    const rawCaptured = typeof probe.stack === "string" ? probe.stack : "";
    let frames = limit <= 0 ? [] : parseStackFrames(rawCaptured);

    // Strip any internal polyfill wrapper frames if present
    for (let i = frames.length - 1; i >= 0; i--) {
      if (frames[i].functionName === "__vaCaptureStackTrace") {
        frames = frames.slice(i + 1);
        break;
      }
    }

    // Strip constructorOpt frames: if native captureStackTrace was absent/failed, match by name and
    // return [] when not found; if native ran, only strip if a matching named frame still remained
    // (never over-strip when native already removed constructorOpt or when constructorOpt is anonymous).
    if (hasValidCtorOpt && frames.length > 0) {
      const ctorName = constructorOpt.name;
      if (ctorName) {
        const matchIdx = frames.findIndex((f) => matchesCtorName(f, ctorName));
        if (matchIdx >= 0) {
          frames = frames.slice(matchIdx + 1);
        } else if (!capturedByNativeWithCtorOpt) {
          frames = [];
        }
      }
    }

    if (Number.isFinite(limit)) {
      frames = frames.slice(0, limit);
    }

    const fallbackRawStack = frames.map((f) => f.rawLine).join("\n");
    const callSites = frames.map((f) => new CallSite(f));

    let cachedStack: unknown;
    let hasCached = false;
    let preparing = false;

    Object.defineProperty(targetObject, "stack", {
      configurable: true,
      enumerable: false,
      get(): unknown {
        if (hasCached) {
          return cachedStack;
        }
        if (preparing) {
          return fallbackRawStack;
        }
        const prepare = (Error as any).prepareStackTrace;
        if (typeof prepare === "function") {
          preparing = true;
          try {
            cachedStack = prepare.call(Error, targetObject, callSites);
            hasCached = true;
            return cachedStack;
          } finally {
            preparing = false;
          }
        }
        cachedStack = fallbackRawStack;
        hasCached = true;
        return cachedStack;
      },
      set(value: unknown): void {
        cachedStack = value;
        hasCached = true;
      },
    });
  }

  defineMethod(Error, "captureStackTrace", __vaCaptureStackTrace);
}
