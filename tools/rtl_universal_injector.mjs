#!/usr/bin/env node
// Universal RTL (bidi auto-direction) injector - the standalone unit extracted
// from the ZCode icon-override engine v7 (Phase 1, Issue 4 of
// docs/GHOST_ENHANCEMENTS_PLAN.md). Applies ONLY the bidi patch: a preload
// snippet that injects <style id="..."> making chat text blocks run the
// Unicode bidi algorithm per paragraph (unicode-bidi: plaintext -> Arabic RTL,
// English LTR, code blocks forced back to LTR) and stamps dir="auto" so text
// alignment follows the detected direction. The renderer reads the profile's
// opt-out env var directly (ZCode: ZCODE_BIDI_OFF=1) - no launcher/main-process
// changes.
//
// Profiles are data-driven; each carries the style id, the opt-out env var,
// the selectors, and an ordered anchor strategy:
//   1. specific anchor (per-app regex, byte-identical to the engine that
//      originated the snippet - ZCode: the tail of the preload-blue
//      __ZCODE_TITLE__ exposure, so the anchor exists on patched trees and on
//      pristine trees once preload-blue has run),
//   2. generic fallback (standalone use only): every
//      contextBridge.exposeInMainWorld("name",...) call site gets the snippet
//      appended as a comma-expression continuation. A broken insertion is
//      caught by the node --check gate BEFORE the candidate is accepted.
//
// Consumed by:
//   - tools/rtl_universal_injector.ps1 (standalone driver, -Apply/-Restore/-Status/-DryRun)
//   - tools/patch_zcode_icon_override.mjs (imports the byte-identical ZCode
//     profile; behavior unchanged)
//
// Asar IO goes through tools/asar_surgery.mjs (ranged reads, in-memory patch,
// streaming rebuild, full verify) - same engine protocol as the ZCode icon
// engine: JSON on stdout, exit 0 = applied or already applied.
//
// CLI:
//   node rtl_universal_injector.mjs <sourceAsar> <candidateOut> <checksDir> <appId>
//       apply mode - writes the candidate asar (the PS driver owns the swap)
//   node rtl_universal_injector.mjs --probe <appId> <sourceAsar>
//       read-only scan: which files have anchors / already-applied markers.
//       Writes NOTHING (backs -DryRun and -Status).
//   node rtl_universal_injector.mjs --selftest <workDir>
//       synthetic-asar round-trip used by tests/rtl_universal_injector.Tests.ps1
import { mkdirSync, writeFileSync, openSync, closeSync, existsSync } from "node:fs";
import { execFileSync } from "node:child_process";
import { join } from "node:path";
import { pathToFileURL } from "node:url";
import {
  parseAsarHeader,
  listSourceEntries,
  readEntryBytes,
  rebuildAsar,
  verifyRebuild,
} from "./asar_surgery.mjs";

const ENGINE_VERSION = 1;

// ---------------------------------------------------------------------------
// App profiles
// ---------------------------------------------------------------------------

// ZCode profile - the selector/env/style values are BYTE-IDENTICAL to the
// engine v7 constants that shipped inside patch_zcode_icon_override.mjs
// (copied verbatim; the icon engine imports this profile).
export const zcodeBidiProfile = {
  appId: "zcode",
  styleId: "zcode-bidi-auto-style",
  optOutEnv: "ZCODE_BIDI_OFF",
  // Chat text blocks that get per-paragraph bidi detection...
  chatSelector:
    '[data-row-id] [data-conversation-selectable="true"] p,[data-streamdown="list-item"],[data-streamdown^="heading-"],[data-streamdown="blockquote"],[data-streamdown="table-cell"],[data-streamdown="table-header-cell"],[data-v4-user-input-collapsible-content="true"],[data-testid="v4-composer-input"]',
  // ...and the code-shaped elements forced back to LTR (unicode-bidi inherits
  // into nested pre/code inside lists/blockquotes).
  codeSelector:
    '[data-streamdown^="code-block"],[data-streamdown^="code-block"] *,[data-streamdown^="mermaid"],[data-streamdown^="mermaid"] *,[data-language],[data-language] *,pre,code,kbd,samp{unicode-bidi:isolate;direction:ltr}',
  // Engine v7 exact anchor: the tail preload-blue writes for the
  // __ZCODE_TITLE__ exposure. preload-bidi appends right after it, so the
  // anchor exists on pristine trees (patches chain within a file) and on v6
  // trees alike.
  anchorRegex:
    /exposeInMainWorld\("__ZCODE_TITLE__",\(process\.argv\.find\(a=>a\.startsWith\("--zcode-title="\)\)\|\|""\)\.slice\(14\)\)/g,
  // When consumed by the ZCode icon engine this MUST stay false so engine v9
  // behavior is byte-identical: the icon engine's own patch set guarantees the
  // specific anchor exists, and the generic fallback would only add sites the
  // v8/v9 engine never touched. The standalone driver flips it to true.
  genericFallback: false,
};

// The standalone injector's view of the same app: same bytes, but the generic
// fallback is allowed because there is no sibling patch set to chain with.
export const standaloneProfiles = {
  zcode: { ...zcodeBidiProfile, genericFallback: true },
};

export function getAppProfile(appId, { standalone = true } = {}) {
  const table = standalone ? standaloneProfiles : { zcode: zcodeBidiProfile };
  const profile = table[appId];
  if (!profile) {
    throw new Error(
      "unknown app '" + appId + "' (known: " + Object.keys(table).join(", ") + ")",
    );
  }
  return profile;
}

// ---------------------------------------------------------------------------
// Snippet + patch construction
// ---------------------------------------------------------------------------

// Comma-expression continuation of the exposure chain - never a statement.
// Byte-identical to the engine v7 BIDI_APPEND when profile values equal the
// ZCode originals (verified by --selftest and the Pester suite).
function buildBidiAppend(p) {
  return `,(() => {
  if (process.env.${p.optOutEnv} === "1") return;
  const sel = '${p.chatSelector}';
  const css = sel + '{unicode-bidi:plaintext;text-align:start}' +
    ',${p.codeSelector}';
  const inject = () => {
    if (document.getElementById("${p.styleId}")) return;
    const el = document.createElement("style");
    el.id = "${p.styleId}";
    el.textContent = css;
    (document.head || document.documentElement).appendChild(el);
  };
  const stamp = (root) => {
    if (!root || root.nodeType !== 1) return;
    const list = root.matches && root.matches(sel) ? [root] : [];
    if (root.querySelectorAll) for (const el of root.querySelectorAll(sel)) list.push(el);
    for (const el of list) {
      if (el.hasAttribute("dir") || (el.closest && el.closest("[data-language]"))) continue;
      el.setAttribute("dir", "auto");
    }
  };
  let started = false;
  const start = () => {
    if (started) return;
    started = true;
    inject();
    stamp(document.body);
    new MutationObserver((muts) => {
      for (const m of muts) for (const n of m.addedNodes) stamp(n);
    }).observe(document.documentElement, { childList: true, subtree: true });
  };
  if (document.readyState === "loading") document.addEventListener("DOMContentLoaded", start, { once: true });
  else start();
})()`;
}

// Balanced-paren matcher starting AT the '(' (index of), skipping string
// literals like the engine's wrapSetAppUserModelIdArg. Returns the index of
// the matching ')' or -1. Template-literal ${} nesting is intentionally not
// tracked (same trade-off as the engine's matcher): a broken insertion is
// caught by the node --check gate before anything is accepted.
function matchParen(src, openIdx) {
  let depth = 1;
  let i = openIdx + 1;
  let inStr = null;
  while (i < src.length) {
    const ch = src[i];
    if (inStr) {
      if (ch === "\\") { i += 2; continue; }
      if (ch === inStr) inStr = null;
      i++;
      continue;
    }
    if (ch === '"' || ch === "'" || ch === "`") { inStr = ch; i++; continue; }
    if (ch === "(") depth++;
    else if (ch === ")") {
      depth--;
      if (depth === 0) return i;
    }
    i++;
  }
  return -1;
}

// Generic fallback: append the snippet after every balanced
// exposeInMainWorld(...) call site, walking sites front-to-back while
// collecting insert positions first (later offsets shift as we insert, so
// apply back-to-front). Call sites not part of an expression-statement-safe
// context fail the node --check gate, which aborts the whole run.
function appendAtExposeCalls(src, append) {
  const needle = "exposeInMainWorld(";
  const positions = [];
  let idx = src.indexOf(needle);
  while (idx !== -1) {
    const close = matchParen(src, idx + needle.length - 1);
    if (close !== -1) positions.push(close + 1);
    idx = src.indexOf(needle, idx + needle.length);
  }
  let out = src;
  for (let i = positions.length - 1; i >= 0; i--) {
    const pos = positions[i];
    out = out.slice(0, pos) + append + out.slice(pos);
  }
  return { src: out, count: positions.length };
}

// The bidi patch object, shaped exactly like a PATCHES entry of the ZCode
// engine ({ name, min, apply(src) -> { src, count } }). Idempotence: a file
// already carrying the style id returns count -1 (the engines treat -1 as
// "already applied"); zero real sites with no -1 anywhere fails the run.
export function makeBidiPatch(profile) {
  const append = buildBidiAppend(profile);
  return {
    name: "preload-bidi",
    min: 1,
    apply: (src) => {
      // Idempotence before any anchor: this patch appends after the matched
      // site, so anchors still match on already-patched files - the style id
      // is the authoritative already-applied probe.
      if (src.includes(profile.styleId)) return { src, count: -1 };
      let count = 0;
      let out = src.replace(profile.anchorRegex, (m) => {
        count++;
        return m + append;
      });
      if (count === 0 && profile.genericFallback) {
        const r = appendAtExposeCalls(out, append);
        out = r.src;
        count = r.count;
      }
      return { src: out, count };
    },
  };
}

// Signature strings the PS driver byte-probes the asar for (update-recovery:
// the app auto-updater replaces app.asar wholesale but leaves marker files).
export function bidiSignatures(profile) {
  return [profile.styleId];
}

// ---------------------------------------------------------------------------
// Apply mode (engine protocol: JSON on stdout, exit 0/1, driver owns the swap)
// ---------------------------------------------------------------------------

function runApply(sourceAsar, candidateOut, checksDir, appId) {
  const profile = getAppProfile(appId, { standalone: true });
  const patch = makeBidiPatch(profile);
  const T0 = process.hrtime.bigint();
  const lap = (from) => Number(process.hrtime.bigint() - from) / 1e6;
  const timings = {};

  const { header, payloadBase } = parseAsarHeader(sourceAsar);
  const results = [];
  const patchedContents = new Map(); // rel -> new utf8 content (changed files)
  const totals = { [patch.name]: 0 };
  const srcFd = openSync(sourceAsar, "r");
  try {
    const tRead = process.hrtime.bigint();
    for (const { rel, node } of listSourceEntries(header)) {
      const before = readEntryBytes(srcFd, payloadBase, node).toString("utf8");
      const r = patch.apply(before);
      // totals mirror the ZCode engine: only REAL sites (count > 0) count;
      // -1 means "already applied" and is recorded in results only.
      if (r.count > 0) totals[patch.name] += r.count;
      if (r.count > 0) {
        // verify-after-patch on the in-memory content
        if (!r.src.includes(profile.styleId)) {
          console.log(JSON.stringify({ ok: false, engineVersion: ENGINE_VERSION, error: `patch verify FAILED after write: marker '${profile.styleId}' missing in ${rel}` }));
          process.exit(1);
        }
        patchedContents.set(rel, r.src);
        results.push({ file: rel, counts: { [patch.name]: r.count } });
      } else if (r.count === -1) {
        results.push({ file: rel, counts: { [patch.name]: -1 } });
      }
    }
    timings.readPatchMs = Math.round(lap(tRead));
  } finally {
    closeSync(srcFd);
  }

  if (totals[patch.name] === 0) {
    const anyAlready = results.some((r) => r.counts[patch.name] === -1);
    if (!anyAlready) {
      console.log(JSON.stringify({
        ok: false,
        engineVersion: ENGINE_VERSION,
        totals,
        results,
        error: "zero patch sites: " + patch.name + " (no anchor matched - the app layout may differ from the profile)",
      }));
      process.exit(1);
    }
  }

  // Syntax gate: node --check every patched js entry BEFORE rebuilding
  // (markers alone cannot catch a structurally broken bundle). Temp copies
  // under checksDir; the candidate asar is not written yet.
  const tSyntax = process.hrtime.bigint();
  mkdirSync(checksDir, { recursive: true });
  const syntaxFailures = [];
  for (const [rel, content] of patchedContents) {
    if (!/\.(js|cjs|mjs)$/.test(rel)) continue;
    const checkPath = join(checksDir, rel.replace(/\//g, "__"));
    writeFileSync(checkPath, content, "utf8");
    try {
      execFileSync(process.execPath, ["--check", checkPath], { stdio: ["ignore", "pipe", "pipe"] });
    } catch (e) {
      syntaxFailures.push({ file: rel, output: String((e && (e.stderr || e.stdout)) || e).trim() });
    }
  }
  timings.syntaxMs = Math.round(lap(tSyntax));
  if (syntaxFailures.length) {
    const f = syntaxFailures[0];
    console.log(JSON.stringify({
      ok: false,
      engineVersion: ENGINE_VERSION,
      totals,
      results,
      error: "node --check rejected " + f.file + " - aborting before rebuild: " + f.output,
      syntaxFailures,
    }));
    process.exit(1);
  }

  // Rebuild + verify (header walk + payload-region byte compare + exact
  // patched-content compare).
  const tRebuild = process.hrtime.bigint();
  const expected = new Map();
  for (const [rel, content] of patchedContents) expected.set(rel, Buffer.from(content, "utf8"));
  const meta = rebuildAsar({
    sourcePath: sourceAsar,
    outPath: candidateOut,
    transform: (rel) => patchedContents.get(rel) ?? null,
  });
  timings.rebuildMs = Math.round(lap(tRebuild));

  const tVerify = process.hrtime.bigint();
  const v = verifyRebuild({ sourcePath: sourceAsar, outPath: candidateOut, expected, meta });
  timings.verifyMs = Math.round(lap(tVerify));
  if (!v.ok) {
    console.log(JSON.stringify({
      ok: false,
      engineVersion: ENGINE_VERSION,
      totals,
      results,
      error: "rebuild verification FAILED: " + v.errors.join("; "),
    }));
    process.exit(1);
  }

  console.log(JSON.stringify({
    ok: true,
    engineVersion: ENGINE_VERSION,
    injector: "rtl-universal",
    app: appId,
    totals,
    results,
    timings,
    patchedFiles: [...patchedContents.keys()],
  }));
  process.exit(0);
}

// ---------------------------------------------------------------------------
// Probe mode (read-only; backs -DryRun and -Status). Writes NOTHING.
// ---------------------------------------------------------------------------

function runProbe(appId, sourceAsar) {
  const profile = getAppProfile(appId, { standalone: true });
  const { header, payloadBase } = parseAsarHeader(sourceAsar);
  const srcFd = openSync(sourceAsar, "r");
  const files = [];
  let scanned = 0;
  try {
    for (const { rel, node } of listSourceEntries(header)) {
      scanned++;
      const content = readEntryBytes(srcFd, payloadBase, node).toString("utf8");
      const already = content.includes(profile.styleId);
      profile.anchorRegex.lastIndex = 0;
      const anchorSites = already ? 0 : (content.match(profile.anchorRegex) || []).length;
      let fallbackSites = 0;
      if (!already && anchorSites === 0 && profile.genericFallback) {
        const needle = "exposeInMainWorld(";
        let idx = content.indexOf(needle);
        while (idx !== -1) {
          if (matchParen(content, idx + needle.length - 1) !== -1) fallbackSites++;
          idx = content.indexOf(needle, idx + needle.length);
        }
      }
      if (already || anchorSites > 0 || fallbackSites > 0) {
        files.push({ file: rel, alreadyApplied: already, anchorSites, fallbackSites });
      }
    }
  } finally {
    closeSync(srcFd);
  }
  const patchedCount = files.filter((f) => f.alreadyApplied).length;
  const siteCount = files.reduce((s, f) => s + f.anchorSites + f.fallbackSites, 0);
  console.log(JSON.stringify({
    ok: true,
    probe: true,
    engineVersion: ENGINE_VERSION,
    app: appId,
    signature: profile.styleId,
    optOutEnv: profile.optOutEnv,
    filesScanned: scanned,
    filesReported: files.length,
    alreadyAppliedFiles: patchedCount,
    patchableSites: siteCount,
    wouldPatch: patchedCount === 0 && siteCount > 0,
    files,
  }));
  process.exit(0);
}

// ---------------------------------------------------------------------------
// Selftest (used by tests/rtl_universal_injector.Tests.ps1): synthetic asar
// with a preload carrying the exact v7 anchor, a generic exposeInMainWorld
// bundle, and an already-patched file; apply (engine path), rebuild, verify,
// probe (no-write), idempotence. Never touches a live app install.
//   node rtl_universal_injector.mjs --selftest <workDir>
// ---------------------------------------------------------------------------

function selftest(workDir) {
  const checks = {};
  const verdict = (ok, extra) => {
    console.log(JSON.stringify({ ok, checks, ...extra }));
    process.exit(ok ? 0 : 1);
  };
  try {
    if (!existsSync(workDir)) mkdirSync(workDir, { recursive: true });
    const srcAsar = join(workDir, "src.asar");
    const outAsar = join(workDir, "out.asar");

    // --- synthetic source asar (one anchored preload + one generic + noise) ---
    const anchorTail =
      'contextBridge.exposeInMainWorld("__ZCODE_TITLE__",(process.argv.find(a=>a.startsWith("--zcode-title="))||"").slice(14));';
    const anchoredPreload =
      'const { contextBridge } = require("electron");\n' + anchorTail + "\n";
    const genericPreload =
      'const { contextBridge } = require("electron");\n' +
      'contextBridge.exposeInMainWorld("ghostApi",{ping:()=>1});\n';
    const alreadyPatched =
      'const s = document.getElementById("' + zcodeBidiProfile.styleId + '");\n';
    const files = [
      { rel: "preload.js", content: anchoredPreload },
      { rel: "generic-preload.cjs", content: genericPreload },
      { rel: "already.js", content: alreadyPatched },
      { rel: "plain.js", content: Buffer.from("console.log(1);\n", "utf8") },
    ];
    const root = { files: {} };
    let off = 0;
    for (const f of files) {
      root.files[f.rel] = { size: f.content.length, offset: String(off) };
      off += f.content.length;
    }
    // mirror live archives: integrity on every entry
    const { sizeBuf, headerBuf } = buildHeaderBlockForSelftest(root, files);
    const fd = openSync(srcAsar, "w");
    try {
      writeSync(fd, sizeBuf);
      writeSync(fd, headerBuf);
      for (const f of files) writeSync(fd, Buffer.from(f.content, "utf8"));
    } finally {
      closeSync(fd);
    }
    checks.builtSource = existsSync(srcAsar);

    // --- apply via the exported engine path (standalone profile) ---
    const out = runApplyInProcess(srcAsar, outAsar, join(workDir, "checks"), "zcode");
    checks.totals = out.totals["preload-bidi"];
    checks.patchedRels = (out.patchedFiles || []).sort();
    // preload.js (specific anchor) + generic-preload.cjs (fallback) patched;
    // already.js skipped as -1; plain.js untouched.
    checks.genericFallbackUsed = checks.patchedRels.includes("generic-preload.cjs");
    checks.anchoredUsed = checks.patchedRels.includes("preload.js");
    checks.snippetByteShape = (() => {
      const cand = parseAsarHeader(outAsar);
      const fd2 = openSync(outAsar, "r");
      try {
        const entry = cand.header.files["preload.js"];
        const content = readEntryBytes(fd2, cand.payloadBase, entry).toString("utf8");
        const trimmed = content.replace(/\s+$/, "");
        return (
          trimmed.startsWith('const { contextBridge } = require("electron");\n') &&
          // the snippet must be a comma-expression continuation of the anchor
          trimmed.includes(".slice(14)),(() => {") &&
          content.includes('el.id = "' + zcodeBidiProfile.styleId + '"') &&
          content.includes('process.env.' + zcodeBidiProfile.optOutEnv + ' === "1"')
        );
      } finally {
        closeSync(fd2);
      }
    })();

    // --- probe: read-only, reports already-applied + remaining sites ---
    const before = readdirNames(workDir);
    const probe = runProbeInProcess("zcode", outAsar);
    checks.probeNoWrite = JSON.stringify(readdirNames(workDir)) === JSON.stringify(before);
    checks.probeAlready = probe.files.some((f) => f.file === "already.js" && f.alreadyApplied);
    checks.probeWouldPatch = probe.wouldPatch === false; // only already-applied sites remain

    // --- idempotence: re-apply on the patched candidate changes nothing ---
    const again = runApplyInProcess(outAsar, join(workDir, "out2.asar"), join(workDir, "checks2"), "zcode");
    checks.idempotent = again.totals["preload-bidi"] === 0 &&
      (again.patchedFiles || []).length === 0 &&
      again.results.some((r) => r.counts["preload-bidi"] === -1);

    // --- unknown app refused ---
    let unknownRefused = false;
    try { getAppProfile("definitely-not-an-app"); } catch { unknownRefused = true; }
    checks.unknownAppRefused = unknownRefused;

    const allOk =
      checks.builtSource && checks.totals === 2 && checks.genericFallbackUsed &&
      checks.anchoredUsed && checks.snippetByteShape && checks.probeNoWrite &&
      checks.probeAlready && checks.probeWouldPatch && checks.idempotent &&
      checks.unknownAppRefused;
    verdict(allOk, allOk ? {} : { error: "selftest checks failed: " + JSON.stringify(checks) });
  } catch (e) {
    verdict(false, { error: String((e && e.stack) || e) });
  }
}

// Minimal helpers for selftest (keep the module's import surface identical to
// the ZCode engine's).
import { writeSync, readdirSync } from "node:fs";
import { buildHeaderBlock, computeIntegrity } from "./asar_surgery.mjs";
function buildHeaderBlockForSelftest(root, files) {
  // attach integrity like live archives carry it
  for (const f of files) {
    const entry = root.files[f.rel];
    entry.integrity = computeIntegrity(Buffer.from(f.content, "utf8"));
  }
  return buildHeaderBlock(root);
}
function readdirNames(dir) { return readdirSync(dir).sort(); }

// In-process variants of the CLI modes returning parsed JSON (selftest uses
// them so a selftest failure reports the real engine result, not a spawn).
function runApplyInProcess(sourceAsar, candidateOut, checksDir, appId) {
  const origLog = console.log;
  const origExit = process.exit;
  let captured = null;
  let exitCode = 0;
  console.log = (line) => { captured = line; };
  process.exit = (code) => { exitCode = code; throw new Error("__EXIT__" + code); };
  try {
    runApply(sourceAsar, candidateOut, checksDir, appId);
  } catch (e) {
    if (!String(e.message).startsWith("__EXIT__")) throw e;
  } finally {
    console.log = origLog;
    process.exit = origExit;
  }
  if (!captured) throw new Error("engine produced no JSON (exit " + exitCode + ")");
  const parsed = JSON.parse(captured);
  if (!parsed.ok) throw new Error("engine apply failed: " + (parsed.error || "unknown"));
  return parsed;
}
function runProbeInProcess(appId, sourceAsar) {
  const origLog = console.log;
  const origExit = process.exit;
  let captured = null;
  console.log = (line) => { captured = line; };
  process.exit = () => { throw new Error("__EXIT__"); };
  try {
    runProbe(appId, sourceAsar);
  } catch (e) {
    if (!String(e.message).startsWith("__EXIT__")) throw e;
  } finally {
    console.log = origLog;
    process.exit = origExit;
  }
  if (!captured) throw new Error("probe produced no JSON");
  return JSON.parse(captured);
}

// --- CLI entry ---
// usage checks mirror the ZCode engine: bad/missing args -> exit 1 with a
// JSON error on stdout.
if (process.argv[1] && pathToFileURL(process.argv[1]).href === import.meta.url) {
  const argv = process.argv.slice(2);
  if (argv[0] === "--selftest") {
    const dir = argv[1];
    if (!dir) {
      console.error("usage: node rtl_universal_injector.mjs --selftest <workDir>");
      process.exit(1);
    }
    selftest(dir);
  } else if (argv[0] === "--probe") {
    const [appId, asar] = argv.slice(1);
    if (!appId || !asar) {
      console.log(JSON.stringify({ ok: false, error: "usage: rtl_universal_injector.mjs --probe <appId> <sourceAsar>" }));
      process.exit(1);
    }
    try {
      runProbe(appId, asar);
    } catch (e) {
      console.log(JSON.stringify({ ok: false, error: String((e && e.message) || e) }));
      process.exit(1);
    }
  } else {
    const [sourceAsar, candidateOut, checksDir, appId] = argv;
    if (!sourceAsar || !candidateOut || !checksDir || !appId) {
      console.log(JSON.stringify({ ok: false, error: "usage: rtl_universal_injector.mjs <sourceAsar> <candidateOut> <checksDir> <appId>" }));
      process.exit(1);
    }
    try {
      runApply(sourceAsar, candidateOut, checksDir, appId);
    } catch (e) {
      console.log(JSON.stringify({ ok: false, error: String((e && (e.stack || e.message)) || e) }));
      process.exit(1);
    }
  }
}
