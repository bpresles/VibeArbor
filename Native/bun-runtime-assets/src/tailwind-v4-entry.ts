import { compile } from "tailwindcss";
// Virtual module provided by build-assets.ts containing embedded Tailwind v4 core CSS.
import { EMBEDDED_TAILWIND_V4_CSS } from "virtual:tailwind-v4-css";

declare const __TAILWIND_V4_VERSION__: string;

export interface StylesheetResult {
  path: string;
  base: string;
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

export type HostLoadModule = (
  id: string,
  base: string,
  resourceHint: "plugin" | "config"
) => Promise<{ path: string; base: string; module: unknown }> | { path: string; base: string; module: unknown };

export interface CreateCompilerOptions {
  base?: string;
  from?: string;
  polyfills?: number;
}

export interface TailwindV4CompilerInstance {
  build(candidates: string[]): string;
  buildIncremental(candidates: string[]): string;
  readonly sources: Array<{ base: string; pattern: string; negated: boolean }>;
  readonly root: unknown;
  readonly features: number;
}

function resolveEmbeddedStylesheet(id: string, base: string): StylesheetResult | null {
  const trimmed = id.trim();
  const normalizedBase = (base ?? "").replace(/\\/g, "/");

  const direct = EMBEDDED_TAILWIND_V4_CSS[trimmed];
  if (typeof direct === "string") {
    return { path: trimmed, base: "tailwindcss", content: direct };
  }

  if (
    normalizedBase === "tailwindcss" ||
    normalizedBase.endsWith("/tailwindcss") ||
    normalizedBase.endsWith("/tailwindcss/")
  ) {
    const rel = trimmed.replace(/^\.\//, "");
    const key = `tailwindcss/${rel}`;
    const content = EMBEDDED_TAILWIND_V4_CSS[key];
    if (typeof content === "string") {
      return { path: key, base: "tailwindcss", content };
    }
  }

  return null;
}

function normalizeStylesheetResult(
  raw: StylesheetResult | string,
  fallbackId: string,
  fallbackBase: string
): StylesheetResult {
  if (typeof raw === "string") {
    return { path: fallbackId, base: fallbackBase || "/", content: raw };
  }
  return {
    path: typeof raw.path === "string" && raw.path.length > 0 ? raw.path : fallbackId,
    base: typeof raw.base === "string" ? raw.base : fallbackBase || "/",
    content: raw.content,
  };
}

/**
 * Creates a Tailwind CSS v4 compiler instance for the given entry CSS.
 *
 * Note: Tailwind v4's `compile()` is asynchronous (resolves `@import` graphs
 * and any `@plugin`/`@config` modules via Promise-returning callbacks). Once
 * `createCompiler(...)` resolves, `build(candidates)` and
 * `buildIncremental(candidates)` are synchronous and return compiled CSS strings.
 */
async function createCompiler(
  entryCSS: string,
  loadStylesheet?: HostLoadStylesheet | null,
  loadModule?: HostLoadModule | null,
  options?: CreateCompilerOptions
): Promise<TailwindV4CompilerInstance> {
  const baseDir = options?.base ?? "/";

  const wrappedLoadStylesheet = async (id: string, base: string): Promise<StylesheetResult> => {
    let hostError: unknown = null;
    if (typeof loadStylesheet === "function") {
      try {
        const res = await loadStylesheet(id, base);
        if (typeof res === "string") {
          return normalizeStylesheetResult(res, id, base);
        }
        if (res && typeof res === "object" && typeof res.content === "string") {
          return normalizeStylesheetResult(res, id, base);
        }
      } catch (err) {
        hostError = err;
      }
    }

    const embedded = resolveEmbeddedStylesheet(id, base);
    if (embedded) {
      return embedded;
    }

    if (hostError) {
      throw hostError;
    }
    throw new Error(`Unable to resolve Tailwind v4 stylesheet "${id}" from base "${base}"`);
  };

  const wrappedLoadModule = async (id: string, base: string, resourceHint: "plugin" | "config") => {
    if (typeof loadModule === "function") {
      const mod = await loadModule(id, base, resourceHint);
      if (mod && typeof mod === "object") {
        return mod as Awaited<ReturnType<NonNullable<Parameters<typeof compile>[1]>["loadModule"] & Function>>;
      }
    }
    throw new Error(
      `Unable to load Tailwind v4 ${resourceHint} module "${id}" from base "${base}": no loadModule callback provided`
    );
  };

  const compiled = await compile(String(entryCSS ?? ""), {
    base: baseDir,
    from: options?.from,
    polyfills: options?.polyfills,
    loadStylesheet: wrappedLoadStylesheet,
    loadModule: wrappedLoadModule,
  });

  return {
    build(candidates: string[]): string {
      return compiled.build(Array.isArray(candidates) ? candidates : []);
    },
    buildIncremental(candidates: string[]): string {
      return compiled.build(Array.isArray(candidates) ? candidates : []);
    },
    sources: compiled.sources,
    root: compiled.root,
    features: compiled.features,
  };
}

const api = {
  createCompiler,
  version: __TAILWIND_V4_VERSION__,
};

(globalThis as Record<string, unknown>).__vibearborTailwindV4 = api;
