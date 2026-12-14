#!/usr/bin/env node
/**
 * Windows PowerShell 5.1 reads a UTF-8 script without BOM using the system
 * ANSI code page. On Chinese Windows that turns UTF-8 Chinese literals into
 * mojibake and can break the parser at string delimiters. Keep every
 * shipped .ps1 explicitly UTF-8 with BOM.
 *
 * Usage:
 *   node scripts/ensure-powershell-bom.mjs          # verify only
 *   node scripts/ensure-powershell-bom.mjs --fix    # prepend BOM when missing
 */
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

export const REPO_ROOT = path.resolve(
  path.dirname(fileURLToPath(import.meta.url)),
  "..",
  "..",
);
export const SCRIPT_DIRS = ["desktop/resources", "gui", "installer", "tools"];
export const UTF8_BOM = Buffer.from([0xef, 0xbb, 0xbf]);
const UTF8_DECODER = new TextDecoder("utf-8", { fatal: true });

function collectScripts(dir) {
  if (!fs.existsSync(dir)) return [];
  return fs
    .readdirSync(dir, { withFileTypes: true })
    .flatMap((entry) => {
      const full = path.join(dir, entry.name);
      if (entry.isDirectory()) return collectScripts(full);
      return entry.isFile() && entry.name.toLowerCase().endsWith(".ps1")
        ? [full]
        : [];
    })
    .sort();
}

export function listPowershellScripts(root = REPO_ROOT) {
  return SCRIPT_DIRS.flatMap((dir) => collectScripts(path.join(root, dir)));
}

export function hasUtf8Bom(bytes) {
  return (
    bytes.length >= 3 &&
    bytes[0] === 0xef &&
    bytes[1] === 0xbb &&
    bytes[2] === 0xbf
  );
}

export function ensurePowershellBom({ root = REPO_ROOT, fix = false } = {}) {
  const fixed = [];
  const errors = [];
  const scripts = listPowershellScripts(root);
  for (const file of scripts) {
    const bytes = fs.readFileSync(file);
    if (hasUtf8Bom(bytes)) {
      try {
        UTF8_DECODER.decode(bytes);
      } catch {
        errors.push(`${path.relative(root, file)}: UTF-8 内容无效`);
      }
      continue;
    }
    if (bytes[0] === 0xff && bytes[1] === 0xfe) {
      errors.push(`${path.relative(root, file)}: 不是 UTF-8，不能自动处理`);
      continue;
    }
    try {
      UTF8_DECODER.decode(bytes);
    } catch {
      errors.push(`${path.relative(root, file)}: 不是有效的 UTF-8`);
      continue;
    }
    if (fix) {
      fs.writeFileSync(file, Buffer.concat([UTF8_BOM, bytes]));
      fixed.push(path.relative(root, file));
    } else {
      errors.push(
        `${path.relative(root, file)}: 缺少 UTF-8 BOM（Windows PowerShell 5.1 会把中文按系统 ANSI 解码）`,
      );
    }
  }
  return { scripts, fixed, errors };
}

const invokedDirectly =
  process.argv[1] &&
  path.resolve(process.argv[1]) === fileURLToPath(import.meta.url);

if (invokedDirectly) {
  const fix = process.argv.includes("--fix");
  const result = ensurePowershellBom({ fix });
  for (const file of result.fixed) console.log(`已补齐 UTF-8 BOM: ${file}`);
  if (result.errors.length) {
    for (const error of result.errors) console.error(error);
    process.exitCode = 1;
  } else {
    console.log(
      `PowerShell UTF-8 BOM 检查通过：${result.scripts.length} 个脚本${fix ? `（修复 ${result.fixed.length} 个）` : ""}`,
    );
  }
}
