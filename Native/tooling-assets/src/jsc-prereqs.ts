const g = globalThis as Record<string, any>;

if (typeof g.self === "undefined") {
  g.self = g;
}
if (typeof g.global === "undefined") {
  g.global = g;
}

if (typeof g.Event === "undefined") {
  g.Event = class Event {
    type: string;
    bubbles: boolean;
    cancelable: boolean;
    composed: boolean;
    defaultPrevented = false;
    cancelBubble = false;
    returnValue = true;
    target: any = null;
    currentTarget: any = null;
    srcElement: any = null;
    eventPhase = 0;
    timeStamp = Date.now();
    isTrusted = false;
    _stopImmediate = false;

    constructor(type: string, init: Record<string, any> = {}) {
      this.type = String(type);
      this.bubbles = Boolean(init.bubbles);
      this.cancelable = Boolean(init.cancelable);
      this.composed = Boolean(init.composed);
    }

    preventDefault(): void {
      if (this.cancelable) {
        this.defaultPrevented = true;
        this.returnValue = false;
      }
    }

    stopPropagation(): void {
      this.cancelBubble = true;
    }

    stopImmediatePropagation(): void {
      this.cancelBubble = true;
      this._stopImmediate = true;
    }

    composedPath(): any[] {
      return [];
    }
  };
}

if (typeof g.CustomEvent === "undefined") {
  const BaseEvent = g.Event;
  g.CustomEvent = class CustomEvent extends BaseEvent {
    detail: unknown;
    constructor(type: string, init: Record<string, any> = {}) {
      super(type, init);
      this.detail = init.detail !== undefined ? init.detail : null;
    }
  };
}

if (typeof g.EventTarget === "undefined") {
  g.EventTarget = class EventTarget {
    private _listeners: Map<string, Array<{ fn: any; capture: boolean; once: boolean }>> = new Map();

    addEventListener(type: string, listener: any, options?: boolean | Record<string, any>): void {
      if (!listener) return;
      const capture = typeof options === "boolean" ? options : Boolean(options?.capture);
      const once = typeof options === "object" && options !== null ? Boolean(options.once) : false;
      const list = this._listeners.get(type) ?? [];
      if (!list.some((entry) => entry.fn === listener && entry.capture === capture)) {
        list.push({ fn: listener, capture, once });
        this._listeners.set(type, list);
      }
    }

    removeEventListener(type: string, listener: any, options?: boolean | Record<string, any>): void {
      if (!listener) return;
      const capture = typeof options === "boolean" ? options : Boolean(options?.capture);
      const list = this._listeners.get(type);
      if (!list) return;
      const next = list.filter((entry) => !(entry.fn === listener && entry.capture === capture));
      if (next.length === 0) this._listeners.delete(type);
      else this._listeners.set(type, next);
    }

    dispatchEvent(event: any): boolean {
      if (!event || typeof event.type !== "string") {
        throw new TypeError("Failed to execute 'dispatchEvent': parameter 1 is not of type 'Event'.");
      }
      if (!event.target) event.target = this;
      event.currentTarget = this;
      const list = this._listeners.get(event.type);
      if (list && list.length > 0) {
        const snapshot = list.slice();
        for (const entry of snapshot) {
          if (event._stopImmediate) break;
          if (entry.once) {
            this.removeEventListener(event.type, entry.fn, entry.capture);
          }
          if (typeof entry.fn === "function") {
            entry.fn.call(this, event);
          } else if (typeof entry.fn?.handleEvent === "function") {
            entry.fn.handleEvent(event);
          }
        }
      }
      return !event.defaultPrevented;
    }
  };
}

if (typeof g.DOMException === "undefined") {
  g.DOMException = class DOMException extends Error {
    code: number;
    constructor(message: string = "", name: string = "Error") {
      super(message);
      this.name = name;
      this.code = 0;
    }
  };
}
