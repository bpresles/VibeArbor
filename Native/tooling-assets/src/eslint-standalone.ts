import "./jsc-prereqs";
import { Linter } from "eslint/universal";
import { defineConfig, globalIgnores } from "eslint/config";
import jsPlugin from "@eslint/js";

type AnyRecord = Record<string, any>;

const api = {
  version: "10.17.0",
  Linter,
  defineConfig,
  globalIgnores,
  jsPlugin,
  jsConfigs: jsPlugin?.configs ?? {},
};

(globalThis as AnyRecord).__vibearborESLintStandalone = api;
