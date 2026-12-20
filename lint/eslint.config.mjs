import js from "@eslint/js";
import globals from "globals";

export default [
  js.configs.recommended,
  {
    files: ["**/*.js", "**/*.mjs", "**/*.cjs"],
    ignores: [
      "website/src/*.js",
      "website/design-review/*.js",
      "runtime/worker.mjs",
      "runtime/*.mjs",
    ],
    languageOptions: { ecmaVersion: "latest", globals: globals.nodeBuiltin },
  },
  {
    files: ["**/*.cjs"],
    languageOptions: { sourceType: "commonjs", globals: globals.node },
  },
  {
    files: ["website/src/*.js", "website/design-review/*.js"],
    languageOptions: { globals: globals.browser },
  },
  {
    files: ["runtime/worker.mjs", "runtime/*.mjs"],
    languageOptions: { globals: globals.worker },
  },
  {
    files: ["website/src/*.js", "website/design-review/*.js"],
    languageOptions: { sourceType: "script" },
  },
  {
    files: [
      "runtime/tests/browser-check.mjs",
      "runtime/tests/check-in-browser.mjs",
    ],
    languageOptions: { globals: globals.browser },
  },
  {
    files: ["runtime/operator-connection.mjs", "runtime/operator-server.mjs"],
    languageOptions: { globals: globals.nodeBuiltin },
  },
];
