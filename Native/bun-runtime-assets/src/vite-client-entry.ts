/**
 * VibeArbor `/@vite/client` HMR Runtime Client for WKWebView.
 *
 * Connects to `/__vibearbor_hmr`, handles incremental CSS updates without losing
 * React/UI state, triggers full reloads on JS/HTML changes, renders a dismissible
 * error overlay (`#__vibearbor_error_overlay`), and exposes
 * `window.__vibearborHMR.createHotContext(url)` for `import.meta.hot`.
 */

interface HmrPayload {
  type: string;
  path?: string;
  css?: string;
  ts?: number;
  paths?: string[];
  message?: string;
  stack?: string;
}

interface HotContext {
  readonly data: Record<string, unknown>;
  accept(depsOrCb?: unknown, cb?: unknown): void;
  dispose(cb: (data: Record<string, unknown>) => void): void;
  prune(cb: (data: Record<string, unknown>) => void): void;
  invalidate(message?: string): void;
  on(event: string, cb: (payload: unknown) => void): void;
  off(event: string, cb: (payload: unknown) => void): void;
  send(event: string, data?: unknown): void;
  decline(): void;
}

const OVERLAY_ID = "__vibearbor_error_overlay";
const MAX_BACKOFF_MS = 10_000;
const INITIAL_BACKOFF_MS = 500;

const hotDataByModule = new Map<string, Record<string, unknown>>();
const eventListeners = new Map<string, Set<(payload: unknown) => void>>();

let activeSocket: WebSocket | null = null;

function createHotContext(url: string): HotContext {
  const key = String(url ?? "");
  let data = hotDataByModule.get(key);
  if (!data) {
    data = {};
    hotDataByModule.set(key, data);
  }

  return {
    get data() {
      return data!;
    },
    accept() {},
    dispose() {},
    prune() {},
    invalidate() {
      if (typeof location !== "undefined") {
        location.reload();
      }
    },
    on(event: string, cb: (payload: unknown) => void) {
      if (typeof cb !== "function") return;
      let set = eventListeners.get(event);
      if (!set) {
        set = new Set();
        eventListeners.set(event, set);
      }
      set.add(cb);
    },
    off(event: string, cb: (payload: unknown) => void) {
      eventListeners.get(event)?.delete(cb);
    },
    send(event: string, payload?: unknown) {
      if (activeSocket && activeSocket.readyState === WebSocket.OPEN) {
        activeSocket.send(JSON.stringify({ type: "custom", event, data: payload }));
      }
    },
    decline() {},
  };
}

function emitEvent(event: string, payload: unknown): void {
  const listeners = eventListeners.get(event);
  if (!listeners) return;
  for (const cb of listeners) {
    try {
      cb(payload);
    } catch (err) {
      console.error("[VibeArbor HMR] listener error:", err);
    }
  }
}

function removeErrorOverlay(): void {
  if (typeof document === "undefined") return;
  document.getElementById(OVERLAY_ID)?.remove();
}

function showErrorOverlay(message: string, stack?: string): void {
  if (typeof document === "undefined") return;
  removeErrorOverlay();

  const overlay = document.createElement("div");
  overlay.id = OVERLAY_ID;
  overlay.setAttribute("role", "dialog");
  overlay.setAttribute("aria-modal", "true");
  overlay.style.cssText = [
    "position:fixed",
    "inset:0",
    "z-index:2147483647",
    "background:rgba(10,12,16,0.88)",
    "backdrop-filter:blur(6px)",
    "-webkit-backdrop-filter:blur(6px)",
    "color:#f8fafc",
    "font-family:ui-monospace,SFMono-Regular,Menlo,Monaco,Consolas,monospace",
    "display:flex",
    "align-items:center",
    "justify-content:center",
    "padding:24px",
    "box-sizing:border-box",
  ].join(";");

  const card = document.createElement("div");
  card.style.cssText = [
    "width:min(760px,100%)",
    "max-height:85vh",
    "overflow:auto",
    "background:#111827",
    "border:1px solid #ef4444",
    "border-top:4px solid #ef4444",
    "border-radius:10px",
    "padding:20px",
    "box-shadow:0 24px 60px rgba(0,0,0,0.65)",
    "box-sizing:border-box",
  ].join(";");

  const header = document.createElement("div");
  header.style.cssText = "display:flex;align-items:center;justify-content:space-between;gap:12px;margin-bottom:12px;";

  const title = document.createElement("div");
  title.textContent = "Build / Runtime Error";
  title.style.cssText = "font-size:14px;font-weight:700;color:#fca5a5;letter-spacing:0.02em;";

  const closeBtn = document.createElement("button");
  closeBtn.type = "button";
  closeBtn.textContent = "Dismiss (ESC)";
  closeBtn.style.cssText = [
    "background:#1f2937",
    "color:#e5e7eb",
    "border:1px solid #374151",
    "border-radius:6px",
    "padding:5px 10px",
    "font-size:12px",
    "cursor:pointer",
    "font-family:inherit",
  ].join(";");

  const msgEl = document.createElement("pre");
  msgEl.textContent = message || "Unknown error";
  msgEl.style.cssText = [
    "margin:0",
    "white-space:pre-wrap",
    "word-break:break-word",
    "font-size:13px",
    "line-height:1.5",
    "color:#fecaca",
  ].join(";");

  header.appendChild(title);
  header.appendChild(closeBtn);
  card.appendChild(header);
  card.appendChild(msgEl);

  if (stack) {
    const stackEl = document.createElement("pre");
    stackEl.textContent = stack;
    stackEl.style.cssText = [
      "margin:14px 0 0",
      "padding-top:12px",
      "border-top:1px solid #1f2937",
      "white-space:pre-wrap",
      "word-break:break-word",
      "font-size:12px",
      "line-height:1.45",
      "color:#9ca3af",
    ].join(";");
    card.appendChild(stackEl);
  }

  overlay.appendChild(card);

  const dismiss = () => {
    overlay.remove();
    document.removeEventListener("keydown", onKeyDown);
  };
  const onKeyDown = (e: KeyboardEvent) => {
    if (e.key === "Escape") dismiss();
  };

  closeBtn.addEventListener("click", dismiss);
  overlay.addEventListener("click", (e) => {
    if (e.target === overlay) dismiss();
  });
  document.addEventListener("keydown", onKeyDown);

  (document.body || document.documentElement).appendChild(overlay);
}

function applyCssUpdate(cssPath: string, cssText: string): void {
  if (typeof document === "undefined") return;
  const styles = document.querySelectorAll("style[data-vite-dev-id]");
  let target: HTMLStyleElement | null = null;
  for (let i = 0; i < styles.length; i++) {
    const el = styles[i] as HTMLStyleElement;
    if (el.getAttribute("data-vite-dev-id") === cssPath) {
      target = el;
      break;
    }
  }

  if (!target) {
    target = document.createElement("style");
    target.setAttribute("data-vite-dev-id", cssPath);
    target.setAttribute("type", "text/css");
    (document.head || document.documentElement).appendChild(target);
  }

  target.textContent = cssText;

  // Disable matching initial <link rel="stylesheet"> tags so removed rules don't linger.
  const links = document.querySelectorAll('link[rel="stylesheet"]');
  for (let i = 0; i < links.length; i++) {
    const link = links[i] as HTMLLinkElement;
    try {
      const parsed = new URL(link.href, location.href);
      if (parsed.pathname === cssPath) {
        link.disabled = true;
      }
    } catch {
      // Ignore malformed link href
    }
  }
}

function handleMessage(raw: string): void {
  let payload: HmrPayload;
  try {
    payload = JSON.parse(raw) as HmrPayload;
  } catch {
    return;
  }

  switch (payload.type) {
    case "connected":
      console.log("[VibeArbor HMR] connected");
      emitEvent("vite:ws:connect", payload);
      break;
    case "css-update":
      removeErrorOverlay();
      if (typeof payload.path === "string" && typeof payload.css === "string") {
        applyCssUpdate(payload.path, payload.css);
        emitEvent("vite:afterUpdate", payload);
      }
      break;
    case "full-reload":
      emitEvent("vite:beforeFullReload", payload);
      if (typeof location !== "undefined") {
        location.reload();
      }
      break;
    case "error":
      emitEvent("vite:error", payload);
      showErrorOverlay(String(payload.message ?? "Unknown error"), payload.stack);
      break;
    default:
      emitEvent(payload.type, payload);
      break;
  }
}

function connect(): void {
  if (typeof window === "undefined" || typeof location === "undefined" || typeof WebSocket === "undefined") {
    return;
  }

  let backoffMs = INITIAL_BACKOFF_MS;
  let reconnectTimer: ReturnType<typeof setTimeout> | null = null;
  const protocol = location.protocol === "https:" ? "wss" : "ws";
  const socketUrl = `${protocol}://${location.host}/__vibearbor_hmr`;

  const openSocket = () => {
    let ws: WebSocket;
    try {
      ws = new WebSocket(socketUrl);
    } catch {
      scheduleReconnect();
      return;
    }

    activeSocket = ws;

    ws.addEventListener("open", () => {
      backoffMs = INITIAL_BACKOFF_MS;
    });

    ws.addEventListener("message", (event) => {
      if (typeof event.data === "string") {
        handleMessage(event.data);
      }
    });

    ws.addEventListener("close", () => {
      if (activeSocket === ws) activeSocket = null;
      emitEvent("vite:ws:disconnect", { url: socketUrl });
      scheduleReconnect();
    });

    ws.addEventListener("error", () => {
      // `close` will follow and schedule reconnect.
    });
  };

  const scheduleReconnect = () => {
    if (reconnectTimer !== null) return;
    const delay = backoffMs;
    backoffMs = Math.min(backoffMs * 2, MAX_BACKOFF_MS);
    reconnectTimer = setTimeout(() => {
      reconnectTimer = null;
      openSocket();
    }, delay);
  };

  openSocket();
}

(globalThis as Record<string, unknown>).__vibearborHMR = {
  createHotContext,
};

connect();
