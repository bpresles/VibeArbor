import postcss from "postcss";
import type { AtRule, Root } from "postcss";
import tailwindcssV3 from "tailwindcss-v3";

declare const __TAILWIND_V3_VERSION__: string;

export interface StylesheetResult {
  path?: string;
  base?: string;
  content: string;
}

export type HostLoadStylesheet = (
  id: string,
  base: string
) =>
  | Promise<StylesheetResult | string | null | undefined>
  | StylesheetResult
  | string
  | null
  | undefined;

export interface TailwindV3CompileOptions {
  css: string;
  config?: Record<string, unknown> | null;
  candidates?: string[];
  loadStylesheet?: HostLoadStylesheet | null;
  from?: string;
}

const EMBEDDED_TAILWIND_V3_CSS: Record<string, string> = {
  "tailwindcss/base": "@tailwind base;",
  "tailwindcss/base.css": "@tailwind base;",
  "tailwindcss/components": "@tailwind components;",
  "tailwindcss/components.css": "@tailwind components;",
  "tailwindcss/utilities": "@tailwind utilities;",
  "tailwindcss/utilities.css": "@tailwind utilities;",
  "tailwindcss/screens": "@tailwind screens;",
  "tailwindcss/screens.css": "@tailwind screens;",
  "tailwindcss/variants": "@tailwind variants;",
  "tailwindcss/variants.css": "@tailwind variants;",
  "tailwindcss/tailwind.css": "@tailwind base;\n@tailwind components;\n@tailwind utilities;",
  "tailwindcss": "@tailwind base;\n@tailwind components;\n@tailwind utilities;",
};

function parseImportRuleParams(params: string): { uri: string; layer: string | null; media: string | null } | null {
  const trimmed = params.trim();
  const match =
    /^(?:url\(\s*)?(?:"([^"]+)"|'([^']+)'|([^)\s]+))(?:\s*\))?(?:\s+(.*))?$/i.exec(trimmed);
  if (!match) return null;
  const uri = match[1] ?? match[2] ?? match[3] ?? "";
  if (!uri || /^(?:https?:)?\/\/|^data:/i.test(uri)) return null;

  let rest = (match[4] ?? "").trim();
  let layer: string | null = null;
  if (rest.toLowerCase().startsWith("layer")) {
    const layerCall = /^layer\(\s*([^)]*)\s*\)\s*(.*)$/i.exec(rest);
    if (layerCall) {
      layer = layerCall[1].trim();
      rest = layerCall[2].trim();
    } else if (/^layer(?:\s+(.*))?$/i.test(rest)) {
      const bareLayer = /^layer(?:\s+(.*))?$/i.exec(rest);
      layer = "";
      rest = (bareLayer?.[1] ?? "").trim();
    }
  }
  return { uri, layer, media: rest.length > 0 ? rest : null };
}

function parentDir(filePath: string): string {
  const norm = filePath.replace(/\\/g, "/");
  const idx = norm.lastIndexOf("/");
  return idx >= 0 ? norm.slice(0, idx) || "/" : "/";
}

async function resolveStylesheetWithFallback(
  id: string,
  base: string,
  loadStylesheet?: HostLoadStylesheet | null
): Promise<{ path: string; base: string; content: string }> {
  let hostError: unknown = null;
  if (typeof loadStylesheet === "function") {
    try {
      const res = await loadStylesheet(id, base);
      if (typeof res === "string") {
        return { path: id, base: parentDir(id), content: res };
      }
      if (res && typeof res === "object" && typeof res.content === "string") {
        const resolvedPath = typeof res.path === "string" && res.path.length > 0 ? res.path : id;
        const resolvedBase = typeof res.base === "string" && res.base.length > 0 ? res.base : parentDir(resolvedPath);
        return { path: resolvedPath, base: resolvedBase, content: res.content };
      }
    } catch (err) {
      hostError = err;
    }
  }

  const embedded = EMBEDDED_TAILWIND_V3_CSS[id.trim()];
  if (typeof embedded === "string") {
    return { path: id.trim(), base: "tailwindcss", content: embedded };
  }

  if (hostError) throw hostError;
  throw new Error(`Unable to resolve stylesheet "${id}" from "${base}"`);
}

async function expandImports(
  root: Root,
  base: string,
  loadStylesheet?: HostLoadStylesheet | null,
  depth = 0
): Promise<void> {
  if (depth > 32) {
    throw new Error(`Exceeded maximum @import recursion depth (32) in "${base}"`);
  }

  const importNodes: AtRule[] = [];
  root.each((node) => {
    if (node.type === "atrule" && node.name.toLowerCase() === "import") {
      importNodes.push(node);
    }
  });

  for (const rule of importNodes) {
    const parsed = parseImportRuleParams(rule.params);
    if (!parsed) continue;

    const loaded = await resolveStylesheetWithFallback(parsed.uri, base, loadStylesheet);
    const childRoot = postcss.parse(loaded.content, { from: loaded.path });
    await expandImports(childRoot, loaded.base, loadStylesheet, depth + 1);

    let nodes = childRoot.nodes.map((n) => n.clone());
    if (parsed.layer !== null) {
      const layerRule = postcss.atRule({ name: "layer", params: parsed.layer });
      layerRule.append(nodes);
      nodes = [layerRule];
    }
    if (parsed.media !== null) {
      const mediaRule = postcss.atRule({ name: "media", params: parsed.media });
      mediaRule.append(nodes);
      nodes = [mediaRule];
    }
    rule.replaceWith(...nodes);
  }
}

/**
 * Compiles Tailwind CSS v3 directives (`@tailwind base|components|utilities`)
 * purely in JavaScript without filesystem globs or Node-only tooling.
 *
 * Returns a `Promise<string>` resolving to the compiled CSS.
 */
async function compile(options: TailwindV3CompileOptions): Promise<string> {
  const css = String(options?.css ?? "");
  const from = options?.from ?? "/input.css";
  const candidates = Array.isArray(options?.candidates) ? options.candidates : [];
  const loadStylesheet = options?.loadStylesheet ?? null;

  const root = postcss.parse(css, { from });
  await expandImports(root, parentDir(from), loadStylesheet);

  const userConfig = options?.config && typeof options.config === "object" ? { ...options.config } : {};
  const resolvedConfig = {
    ...userConfig,
    content: [{ raw: candidates.join(" "), extension: "html" }],
  };

  const result = await postcss([tailwindcssV3(resolvedConfig as Parameters<typeof tailwindcssV3>[0])]).process(root, {
    from,
    map: false,
  });

  return result.css;
}

(globalThis as Record<string, unknown>).__vibearborTailwindV3 = {
  compile,
  version: __TAILWIND_V3_VERSION__,
};
