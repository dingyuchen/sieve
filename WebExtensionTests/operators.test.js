const { test } = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const { operators } = require("../Extensions/WebExtension/Resources/procedural.js");

test("Swift and JavaScript recognize the same procedural operators", () => {
  const parser = fs.readFileSync(path.join(__dirname, "../Packages/SieveKit/Sources/FilterKit/RuleParser.swift"), "utf8");
  const list = /\bproceduralPseudoClasses\s*(?::[^=]*)?=\s*\[([^\]]*)\]/.exec(parser);
  assert.ok(list, "Swift proceduralPseudoClasses array exists");
  const swiftOperators = Array.from(list[1].matchAll(/":([a-z-]+)\("/g), (match) => match[1]);
  assert.deepEqual(new Set(swiftOperators), new Set(operators.filter((op) => op !== "has")));
});
