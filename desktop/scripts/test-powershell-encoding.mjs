#!/usr/bin/env node
/**
 * Regression guard for the v1.3.0 Steam one-click failure: the packaged
 * UTF-8 scripts lost their BOM, and Windows PowerShell 5.1 rejected them with
 * parser errors under the Chinese ANSI code page.
 */
import path from "node:path";
import { spawnSync } from "node:child_process";
import assert from "node:assert/strict";
import {
  REPO_ROOT,
  ensurePowershellBom,
} from "./ensure-powershell-bom.mjs";

const result = ensurePowershellBom({ root: REPO_ROOT, fix: false });
assert.equal(
  result.errors.length,
  0,
  `存在不兼容 Windows PowerShell 5.1 的脚本：\n${result.errors.join("\n")}`,
);
assert.ok(result.scripts.length >= 10, "未找到预期的 PowerShell 脚本");

if (process.platform === "win32") {
  const parser = [
    "$t=$null; $e=$null;",
    "[void][System.Management.Automation.Language.Parser]::ParseFile($env:NT_PS_PARSE_FILE,[ref]$t,[ref]$e);",
    "if ($e -and $e.Count -gt 0) { $e | ForEach-Object { Write-Output $_.Message }; exit 1 }",
  ].join(" ");
  for (const file of result.scripts) {
    const checked = spawnSync(
      "powershell.exe",
      ["-NoProfile", "-NonInteractive", "-Command", parser],
      {
        env: { ...process.env, NT_PS_PARSE_FILE: file },
        encoding: "utf8",
        timeout: 20_000,
        windowsHide: true,
      },
    );
    assert.equal(
      checked.status,
      0,
      `Windows PowerShell 5.1 解析失败：${path.relative(REPO_ROOT, file)}\n${checked.stdout || ""}\n${checked.stderr || checked.error || ""}`,
    );
  }
  console.log(
    `Windows PowerShell 5.1 兼容性检查通过：${result.scripts.length} 个脚本全部可解析且带 UTF-8 BOM`,
  );
} else {
  console.log(
    `PowerShell UTF-8 BOM 检查通过：${result.scripts.length} 个脚本（非 Windows 跳过 5.1 解析）`,
  );
}
