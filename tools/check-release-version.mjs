#!/usr/bin/env node
// Release gate: a tag may only publish binaries whose version is identical in
// every manifest. The updater accepts only final vX.Y.Z NSIS assets from the
// official repository, so a mismatched tag must stop CI before any upload.
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const read = (rel) => fs.readFileSync(path.join(root, rel), "utf8");
const pkg = JSON.parse(read("desktop/package.json"));
const tauri = JSON.parse(read("desktop/src-tauri/tauri.conf.json"));
const cargo = read("desktop/src-tauri/Cargo.toml");
const cargoVersion = cargo.match(/^version\s*=\s*"([^"]+)"/m)?.[1];
const cargoName = cargo.match(/^name\s*=\s*"([^"]+)"/m)?.[1];
const tag = process.argv[2] || process.env.GITHUB_REF_NAME || "";
const version = tag.replace(/^v/, "");
const failures = [];

if (!/^v\d+\.\d+\.\d+$/.test(tag)) failures.push(`tag must be a final release vX.Y.Z, got ${JSON.stringify(tag)}`);
const versions = { "package.json": pkg.version, "tauri.conf.json": tauri.version, "Cargo.toml": cargoVersion };
for (const [file, value] of Object.entries(versions)) {
  if (value !== version) failures.push(`${file}: version ${value} != tag ${version}`);
}
if (pkg.name !== "network-toolkit") failures.push(`package.json name must be network-toolkit, got ${pkg.name}`);
if (tauri.productName !== "network-toolkit") failures.push(`tauri productName must be network-toolkit, got ${tauri.productName}`);
if (cargoName !== "network-toolkit") failures.push(`Cargo package name must be network-toolkit, got ${cargoName}`);
if (tauri.identifier !== "com.mosesmuxixie.parallelnetwork") failures.push("Tauri identifier changed; existing installations would not upgrade in place");

if (failures.length) {
  console.error("Release metadata check failed:\n - " + failures.join("\n - "));
  process.exit(1);
}
console.log(`release metadata OK: v${version}, product network-toolkit, identifier ${tauri.identifier}`);
