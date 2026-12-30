import "./jsc-prereqs";
import * as prettier from "prettier/standalone";
import * as estreePlugin from "prettier/plugins/estree";
import * as babelPlugin from "prettier/plugins/babel";
import * as typescriptPlugin from "prettier/plugins/typescript";
import * as postcssPlugin from "prettier/plugins/postcss";
import * as htmlPlugin from "prettier/plugins/html";
import * as markdownPlugin from "prettier/plugins/markdown";
import * as yamlPlugin from "prettier/plugins/yaml";
import * as graphqlPlugin from "prettier/plugins/graphql";

type AnyRecord = Record<string, any>;

function unwrapPlugin(mod: AnyRecord): AnyRecord {
  if (mod && mod.default && typeof mod.default === "object" && !mod.parsers) {
    return mod.default;
  }
  return mod;
}

const plugins = [
  unwrapPlugin(estreePlugin),
  unwrapPlugin(babelPlugin),
  unwrapPlugin(typescriptPlugin),
  unwrapPlugin(postcssPlugin),
  unwrapPlugin(htmlPlugin),
  unwrapPlugin(markdownPlugin),
  unwrapPlugin(yamlPlugin),
  unwrapPlugin(graphqlPlugin),
];

const api = {
  version: prettier.version || "3.10.3",
  plugins,
  format(code: string, options: AnyRecord = {}) {
    const userPlugins = Array.isArray(options.plugins) ? options.plugins : [];
    return prettier.format(code, {
      ...options,
      plugins: [...plugins, ...userPlugins],
    });
  },
  check(code: string, options: AnyRecord = {}) {
    const userPlugins = Array.isArray(options.plugins) ? options.plugins : [];
    return prettier.check(code, {
      ...options,
      plugins: [...plugins, ...userPlugins],
    });
  },
  getSupportInfo() {
    return prettier.getSupportInfo({ plugins });
  },
};

(globalThis as AnyRecord).__vibearborPrettier = api;
