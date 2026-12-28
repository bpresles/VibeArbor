import * as path from "node:path";

const SCRIPT_DIR = import.meta.dir;
const REPO_ROOT = path.resolve(SCRIPT_DIR, "../..");
const OUT_DIR = path.join(REPO_ROOT, "Native/build/BunRuntime");
const JSC_BIN = "/System/Library/Frameworks/JavaScriptCore.framework/Versions/A/Helpers/jsc";

async function runJsc(label: string, script: string): Promise<string> {
  const proc = Bun.spawn([JSC_BIN, "-e", script], {
    cwd: REPO_ROOT,
    stdout: "pipe",
    stderr: "pipe",
  });
  const [stdout, stderr, exitCode] = await Promise.all([
    new Response(proc.stdout).text(),
    new Response(proc.stderr).text(),
    proc.exited,
  ]);
  if (exitCode !== 0) {
    throw new Error(`[${label}] jsc exited with ${exitCode}\nstdout:\n${stdout}\nstderr:\n${stderr}`);
  }
  return stdout.trim();
}

async function testTailwindV4(): Promise<void> {
  const bundlePath = path.join(OUT_DIR, "tailwind-v4-compiler.js");
  const out = await runJsc(
    "tailwind-v4",
    `
    load(${JSON.stringify(bundlePath)});
    if (!globalThis.__vibearborTailwindV4 || typeof globalThis.__vibearborTailwindV4.createCompiler !== "function") {
      throw new Error("Missing __vibearborTailwindV4.createCompiler");
    }
    var done = false;
    var err = null;
    (async function() {
      var entryCSS = "@import 'tailwindcss';\\n@custom-variant dark (&:where([data-theme=dark], [data-theme=dark] *));\\n@theme { --color-brand: #1e3a5f; }";
      var compiler = await __vibearborTailwindV4.createCompiler(entryCSS, null, null);
      var css = compiler.build(["flex", "bg-brand", "dark:bg-slate-900/50", "w-[34.5rem]", "bg-(--brand)"]);
      if (css.indexOf(".flex") === -1) throw new Error("Missing .flex");
      if (css.indexOf(".bg-brand") === -1) throw new Error("Missing .bg-brand");
      if (css.indexOf("#1e3a5f") === -1) throw new Error("Missing #1e3a5f");
      if (css.indexOf("[data-theme=dark]") === -1) throw new Error("Missing dark custom-variant");
      if (css.indexOf("34.5rem") === -1) throw new Error("Missing w-[34.5rem]");
      if (css.indexOf("var(--brand)") === -1) throw new Error("Missing bg-(--brand)");

      var cssInc = compiler.buildIncremental(["p-4"]);
      if (cssInc.indexOf(".p-4") === -1 || cssInc.indexOf(".flex") === -1) {
        throw new Error("buildIncremental did not retain/append candidates");
      }

      // Test host loadStylesheet delegation + fallback
      var customCompiler = await __vibearborTailwindV4.createCompiler(
        "@import 'tailwindcss';\\n@import './tokens.css';\\n.btn { @apply px-2 py-1; }",
        function(id, base) {
          if (id === "./tokens.css") {
            return { path: "/src/tokens.css", base: "/src", content: "@theme { --color-accent: #ff5500; }" };
          }
          return null;
        },
        null,
        { base: "/src" }
      );
      var customCss = customCompiler.build(["bg-accent"]);
      if (customCss.indexOf("#ff5500") === -1 || customCss.indexOf(".btn") === -1) {
        throw new Error("Custom loadStylesheet or @apply failed");
      }
      print(JSON.stringify({ version: __vibearborTailwindV4.version, bytes: css.length, customBytes: customCss.length }));
      done = true;
    })().catch(function(e) {
      err = e;
      done = true;
    });
    drainMicrotasks();
    if (err) throw err;
    if (!done) throw new Error("V4 async test did not finish");
    `
  );
  console.log("PASS tailwind-v4:", out);
}

async function testTailwindV3(): Promise<void> {
  const bundlePath = path.join(OUT_DIR, "tailwind-v3-compiler.js");
  const out = await runJsc(
    "tailwind-v3",
    `
    load(${JSON.stringify(bundlePath)});
    if (!globalThis.__vibearborTailwindV3 || typeof globalThis.__vibearborTailwindV3.compile !== "function") {
      throw new Error("Missing __vibearborTailwindV3.compile");
    }
    var done = false;
    var err = null;
    (async function() {
      var css1 = await __vibearborTailwindV3.compile({
        css: "@tailwind base;\\n@tailwind components;\\n@tailwind utilities;",
        config: {},
        candidates: ["flex", "text-lg", "p-4"],
        loadStylesheet: null
      });
      if (css1.indexOf("display: flex") === -1) throw new Error("Missing display: flex");
      if (css1.indexOf(".flex") === -1) throw new Error("Missing .flex");
      if (css1.indexOf(".text-lg") === -1) throw new Error("Missing .text-lg");
      if (css1.indexOf(".p-4") === -1) throw new Error("Missing .p-4");
      if (css1.indexOf("box-sizing") === -1) throw new Error("Missing preflight box-sizing");

      var css2 = await __vibearborTailwindV3.compile({
        css: "@import './vars.css';\\n@tailwind components;\\n@tailwind utilities;\\n@layer components { .card { @apply p-2 bg-brand; } }",
        config: { theme: { extend: { colors: { brand: "#1e3a5f" } } } },
        candidates: ["card", "mt-2"],
        from: "/src/index.css",
        loadStylesheet: function(id) {
          if (id === "./vars.css") return ":root { --x: 1; }";
          return null;
        }
      });
      if (css2.indexOf("--x: 1") === -1) throw new Error("Missing imported CSS");
      if (css2.indexOf(".card") === -1) throw new Error("Missing @apply .card");
      if (css2.indexOf("30 58 95") === -1 && css2.indexOf("#1e3a5f") === -1) {
        throw new Error("Missing extended brand color");
      }
      print(JSON.stringify({ version: __vibearborTailwindV3.version, bytes1: css1.length, bytes2: css2.length }));
      done = true;
    })().catch(function(e) {
      err = e;
      done = true;
    });
    drainMicrotasks();
    if (err) throw err;
    if (!done) throw new Error("V3 async test did not finish");
    `
  );
  console.log("PASS tailwind-v3:", out);
}

async function testViteClient(): Promise<void> {
  const bundlePath = path.join(OUT_DIR, "vite-client.js");
  // 1. Bare JSC parse + execution test
  const bareOut = await runJsc(
    "vite-client-bare",
    `
    load(${JSON.stringify(bundlePath)});
    var hot = globalThis.__vibearborHMR.createHotContext("/src/App.tsx");
    hot.accept();
    hot.dispose(function(){});
    hot.on("vite:afterUpdate", function(){});
    if (typeof hot.data !== "object") throw new Error("hot.data missing");
    print("bare-ok");
    `
  );

  // 2. Simulated WKWebView DOM + WebSocket HMR flow in JSC
  const domOut = await runJsc(
    "vite-client-dom",
    `
    var reloads = 0;
    var timers = [];
    var sockets = [];
    var headChildren = [];
    var bodyChildren = [];
    var docListeners = {};

    function makeEl(tag) {
      var attrs = {};
      var listeners = {};
      var el = {
        tagName: tag.toUpperCase(),
        id: "",
        type: "",
        textContent: "",
        style: { cssText: "" },
        children: [],
        setAttribute: function(k, v) { attrs[k] = String(v); if (k === "id") this.id = String(v); },
        getAttribute: function(k) { return Object.prototype.hasOwnProperty.call(attrs, k) ? attrs[k] : null; },
        appendChild: function(child) { this.children.push(child); return child; },
        remove: function() {
          var idx = bodyChildren.indexOf(this);
          if (idx !== -1) bodyChildren.splice(idx, 1);
          var hidx = headChildren.indexOf(this);
          if (hidx !== -1) headChildren.splice(hidx, 1);
        },
        addEventListener: function(ev, fn) { (listeners[ev] = listeners[ev] || []).push(fn); },
        dispatchEvent: function(ev) {
          var list = listeners[ev.type] || [];
          for (var i = 0; i < list.length; i++) list[i](ev);
        }
      };
      return el;
    }

    globalThis.window = globalThis;
    globalThis.console = { log: function(){}, warn: function(){}, error: function(){} };
    globalThis.location = {
      protocol: "http:",
      host: "127.0.0.1:5173",
      href: "http://127.0.0.1:5173/",
      reload: function() { reloads++; }
    };
    globalThis.setTimeout = function(fn, ms) { timers.push({ fn: fn, ms: ms }); return timers.length; };
    globalThis.clearTimeout = function() {};
    globalThis.document = {
      head: { appendChild: function(el) { headChildren.push(el); return el; } },
      body: { appendChild: function(el) { bodyChildren.push(el); return el; } },
      documentElement: { appendChild: function(el) { bodyChildren.push(el); return el; } },
      createElement: makeEl,
      getElementById: function(id) {
        for (var i = 0; i < bodyChildren.length; i++) if (bodyChildren[i].id === id) return bodyChildren[i];
        return null;
      },
      querySelectorAll: function(sel) {
        if (sel === "style[data-vite-dev-id]") {
          return headChildren.filter(function(el) { return el.tagName === "STYLE" && el.getAttribute("data-vite-dev-id") !== null; });
        }
        return [];
      },
      addEventListener: function(ev, fn) { (docListeners[ev] = docListeners[ev] || []).push(fn); },
      removeEventListener: function(ev, fn) {
        if (!docListeners[ev]) return;
        docListeners[ev] = docListeners[ev].filter(function(x) { return x !== fn; });
      }
    };
    globalThis.WebSocket = function(url) {
      var wsListeners = {};
      var sock = {
        url: url,
        readyState: 1,
        sent: [],
        send: function(d) { this.sent.push(d); },
        addEventListener: function(ev, fn) { (wsListeners[ev] = wsListeners[ev] || []).push(fn); },
        emit: function(ev, payload) {
          var list = wsListeners[ev] || [];
          for (var i = 0; i < list.length; i++) list[i](payload);
        }
      };
      sockets.push(sock);
      return sock;
    };
    globalThis.WebSocket.OPEN = 1;

    load(${JSON.stringify(bundlePath)});

    if (sockets.length !== 1 || sockets[0].url !== "ws://127.0.0.1:5173/__vibearbor_hmr") {
      throw new Error("Unexpected WebSocket url: " + (sockets[0] && sockets[0].url));
    }
    var sock = sockets[0];
    sock.emit("open", {});
    sock.emit("message", { data: JSON.stringify({ type: "connected" }) });
    sock.emit("message", { data: JSON.stringify({ type: "css-update", path: "/src/index.css", css: ".a{color:red}", ts: 1 }) });
    sock.emit("message", { data: JSON.stringify({ type: "css-update", path: "/src/index.css", css: ".a{color:blue}", ts: 2 }) });

    var styles = document.querySelectorAll("style[data-vite-dev-id]");
    if (styles.length !== 1 || styles[0].textContent !== ".a{color:blue}") {
      throw new Error("CSS update failed: " + JSON.stringify(styles));
    }

    sock.emit("message", { data: JSON.stringify({ type: "error", message: "SyntaxError: bad token", stack: "at app.tsx:1" }) });
    if (!document.getElementById("__vibearbor_error_overlay")) {
      throw new Error("Error overlay not rendered");
    }
    var escList = docListeners["keydown"] || [];
    for (var i = 0; i < escList.length; i++) escList[i]({ key: "Escape" });
    if (document.getElementById("__vibearbor_error_overlay")) {
      throw new Error("Error overlay did not dismiss on ESC");
    }

    sock.emit("message", { data: JSON.stringify({ type: "full-reload", paths: ["/src/App.tsx"] }) });
    if (reloads !== 1) throw new Error("Full reload not triggered");

    sock.emit("close", {});
    if (timers.length !== 1 || timers[0].ms !== 500) throw new Error("Expected 500ms initial backoff");
    timers[0].fn();
    sockets[1].emit("close", {});
    if (timers.length !== 2 || timers[1].ms !== 1000) throw new Error("Expected 1000ms exponential backoff");

    print(JSON.stringify({ bare: ${JSON.stringify(bareOut)}, reloads: reloads, reconnectBackoffs: [timers[0].ms, timers[1].ms] }));
    `
  );
  console.log("PASS vite-client:", domOut);
}

await testTailwindV4();
await testTailwindV3();
await testViteClient();
