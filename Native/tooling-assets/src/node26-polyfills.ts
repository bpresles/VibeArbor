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
