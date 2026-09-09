#!/usr/bin/env node
// Screenshot capture for the in-app user guide (docs/user/*.md).
//
// Flow:
//   1. Parse flags. `--help` is answered before any dependency is loaded, so
//      the usage text works without `npm ci`.
//   2. Read the manifest (docs/user/screenshots.json by default; contract in
//      specs/039-user-guide-full/contracts/screenshot-manifest.md).
//   3. Launch headless Chromium, sign in once at `${base}/sign-in` as the demo
//      admin and keep the session cookies (storage state), then resolve the
//      `:name` placeholders the manifest's routes use (defaults.placeholders)
//      by reading them out of the running app.
//   4. For every entry x theme (light, dark): open a fresh context with the
//      entry's viewport and device scale factor, the saved cookies and an init
//      script that stores the theme in localStorage["phx:theme"] (the key the
//      root layout reads before first paint); navigate to the entry's route
//      (refusing a page the app redirected away from), hide every `hide`
//      selector, run its actions in order, paint every `mask` selector over
//      with the page background, then capture the clip (`"page"` = the whole
//      scrollable page, `"viewport"` = what fits on screen, anything else =
//      that element) into a temp dir. `mask` and `hide` are
//      the manifest's `defaults` lists plus the entry's own.
//   5. Compare each capture with the stored PNG under images/<id>-<theme>.png
//      using pixelmatch (threshold 0.1). More than 0.5% differing pixels, or a
//      size difference, counts as changed; a missing stored image is new.
//   6. Print one line per entry x theme. With `--accept`, changed and new
//      captures replace the stored images; without it nothing on disk is
//      touched. Exit 0 when nothing changed, 2 when something did, 1 when an
//      entry failed (the run continues past a failing entry), 64 on bad usage.
//
// Only playwright, pixelmatch and pngjs are used, all imported lazily.

import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";

// --- Sign-in form selectors -------------------------------------------------
// Both sign-in pages share the field names: the stock AshAuthentication form
// (PRO installations, deps/ash_authentication_phoenix .../password/sign_in_form.ex
// builds it with `as: "user"`, identity field :email, password field :password)
// and the Free-mode form in lib/reactive_proxy_web/live/sign_in_live.ex
// (`Form.for_action(..., as: "user", id: "free-mode-sign-in-form")`).
// The submit button is the one inside the form that owns the password field.
const SIGN_IN_PATH = "/sign-in";
const EMAIL_SELECTOR = 'input[name="user[email]"]';
const PASSWORD_SELECTOR = 'input[name="user[password]"]';
const SUBMIT_SELECTOR = 'form:has(input[name="user[password]"]) button[type="submit"]';

// Theme storage: lib/reactive_proxy_web/components/layouts/root.html.heex
// reads localStorage["phx:theme"] ("light" | "dark", absent = system) before
// the first paint and sets <html data-theme="...">.
const THEME_STORAGE_KEY = "phx:theme";
const THEMES = ["light", "dark"];

const DEFAULT_EMAIL = "docs-admin@example.com";
const DEFAULT_PASSWORD = "docs-admin-demo-password";

const ACTION_TIMEOUT_MS = 10_000;
const NAVIGATION_TIMEOUT_MS = 30_000;
const PIXELMATCH_THRESHOLD = 0.1;
const CHANGED_PERCENT = 0.5;

// --- Route placeholders -----------------------------------------------------
// A manifest route may name a row the seed creates but cannot pin an id for
// (`mix docs.seed_demo` lets the database mint uuids, so a literal id in the
// manifest would go stale on the next seeded database). Every `:name` segment
// is resolved once, right after sign-in, from `defaults.placeholders[name]` in
// the manifest:
//
//   {"route": "/monitor", "select": "[data-tenant-switch]",
//    "attribute": "data-tenant-switch", "contains": "Acme"}
//
// The resolver opens `route`, waits for `select`, takes the first match whose
// text contains `contains` (or simply the first when `contains` is absent) and
// reads `attribute` off it. `--var name=value` skips the resolver for one name.
function placeholderNames(routes) {
  const names = new Set();
  for (const route of routes) {
    for (const match of route.matchAll(/:([a-z_][a-z0-9_]*)/g)) names.add(match[1]);
  }
  return names;
}

// Replaces every `:name` in a route with its resolved value. An unresolved
// placeholder is fatal for that entry: navigating to the literal `:name`
// lands on some other page (or a redirect to sign-in) and would quietly
// capture the wrong screen.
function substitutePlaceholders(route, values) {
  return route.replace(/:([a-z_][a-z0-9_]*)/g, (whole, name) => {
    const value = values[name];
    if (!value) throw new Error(`route placeholder ${whole} is unresolved`);
    return value;
  });
}

async function resolveOne(page, base, spec) {
  await page.goto(base + spec.route, { waitUntil: "load", timeout: NAVIGATION_TIMEOUT_MS });
  await page.locator(spec.select).first().waitFor({ state: "attached", timeout: ACTION_TIMEOUT_MS });
  return page.evaluate(
    ({ select, attribute, contains }) => {
      const found = [...document.querySelectorAll(select)];
      const wanted = contains ? found.find((el) => (el.textContent || "").includes(contains)) : found[0];
      return wanted?.getAttribute(attribute) ?? null;
    },
    { select: spec.select, attribute: spec.attribute, contains: spec.contains ?? null }
  );
}

async function resolvePlaceholders(browser, base, storageState, routes, specs, overrides) {
  const needed = placeholderNames(routes);
  const values = {};
  for (const name of needed) if (name in overrides) values[name] = overrides[name];

  const toResolve = [...needed].filter((name) => !(name in overrides));
  const unknown = toResolve.filter((name) => !specs[name]);
  if (unknown.length > 0) {
    throw new Error(
      `no defaults.placeholders entry for route placeholder(s): ${unknown.join(", ")}` +
        ` (or pass --var ${unknown[0]}=…)`
    );
  }
  if (toResolve.length === 0) return values;

  const context = await browser.newContext({ storageState });
  try {
    const page = await context.newPage();
    page.setDefaultTimeout(ACTION_TIMEOUT_MS);
    for (const name of toResolve) {
      let value;
      try {
        value = await resolveOne(page, base, specs[name]);
      } catch (err) {
        throw new Error(`resolving :${name} failed: ${firstLine(err.message)}`);
      }
      if (!value) throw new Error(`resolving :${name} found nothing — is the demo data seeded?`);
      values[name] = value;
    }
  } finally {
    await context.close();
  }
  return values;
}

const EXIT_OK = 0;
const EXIT_ERROR = 1;
const EXIT_CHANGED = 2;
const EXIT_USAGE = 64;

const USAGE = `usage: node capture.mjs --base URL [--manifest PATH] [--only ID] [--var NAME=VALUE]
                       [--accept] [--help]

  --base URL       Root of a running server seeded with demo data,
                   e.g. http://localhost:4009
  --manifest PATH  Manifest to read (default: ../../docs/user/screenshots.json
                   relative to this script). Images live next to it under
                   images/<id>-<theme>.png.
  --only ID        Capture only this entry (repeatable).
  --var NAME=VALUE Fix a route placeholder instead of resolving it from the
                   manifest's defaults.placeholders (repeatable).
  --accept         Overwrite stored images for changed and new captures.
  --help           Show this text.

Signs in as $DOCS_ADMIN_EMAIL / $DOCS_ADMIN_PASSWORD
(default ${DEFAULT_EMAIL} / ${DEFAULT_PASSWORD}).

Exit code: 0 nothing changed, 2 something changed or is new,
1 an entry failed, 64 bad usage.`;

const SCRIPT_DIR = path.dirname(fileURLToPath(import.meta.url));
const DEFAULT_MANIFEST = path.resolve(SCRIPT_DIR, "../../docs/user/screenshots.json");

// --- Argument parsing -------------------------------------------------------

function parseArgs(argv) {
  const opts = { base: null, manifest: DEFAULT_MANIFEST, only: [], vars: {}, accept: false, help: false };
  const takesValue = new Set(["--base", "--manifest", "--only", "--var"]);

  for (let i = 0; i < argv.length; i++) {
    let arg = argv[i];
    let value = null;
    const eq = arg.indexOf("=");
    if (arg.startsWith("--") && eq > 0) {
      value = arg.slice(eq + 1);
      arg = arg.slice(0, eq);
    }

    if (takesValue.has(arg)) {
      if (value === null) {
        if (i + 1 >= argv.length) throw new UsageError(`${arg} needs a value`);
        value = argv[++i];
      }
      if (arg === "--base") opts.base = value;
      else if (arg === "--manifest") opts.manifest = path.resolve(value);
      else if (arg === "--only") opts.only.push(value);
      else {
        const eqAt = value.indexOf("=");
        if (eqAt <= 0) throw new UsageError(`--var needs NAME=VALUE, got ${value}`);
        opts.vars[value.slice(0, eqAt)] = value.slice(eqAt + 1);
      }
    } else if (arg === "--accept") {
      opts.accept = true;
    } else if (arg === "--help" || arg === "-h") {
      opts.help = true;
    } else {
      throw new UsageError(`unknown argument: ${arg}`);
    }
  }
  return opts;
}

class UsageError extends Error {}

// --- Manifest ---------------------------------------------------------------

function readManifest(manifestPath, only) {
  let manifest;
  try {
    manifest = JSON.parse(fs.readFileSync(manifestPath, "utf8"));
  } catch (err) {
    throw new Error(`cannot read manifest ${manifestPath}: ${err.message}`);
  }
  if (!Array.isArray(manifest.entries)) throw new Error(`${manifestPath}: "entries" must be an array`);

  const defaults = manifest.defaults?.viewport ?? { width: 1280, height: 800, scale: 2 };
  // Applied to every entry on top of its own lists: `mask` paints the page
  // background over a box (a timestamp that moves between runs), `hide`
  // removes it outright (floating dev-only chrome that has no place in the
  // guide and no box worth reserving).
  const commonMask = manifest.defaults?.mask ?? [];
  const commonHide = manifest.defaults?.hide ?? [];
  const placeholderSpecs = manifest.defaults?.placeholders ?? {};
  let entries = manifest.entries;
  if (only.length > 0) {
    const wanted = new Set(only);
    const known = new Set(entries.map((e) => e.id));
    const missing = only.filter((id) => !known.has(id));
    if (missing.length > 0) throw new UsageError(`no manifest entry with id: ${missing.join(", ")}`);
    entries = entries.filter((e) => wanted.has(e.id));
  }
  return {
    defaults,
    commonMask,
    commonHide,
    placeholderSpecs,
    entries,
    imagesDir: path.join(path.dirname(manifestPath), "images"),
  };
}

// --- Browser work -----------------------------------------------------------

async function signIn(browser, base, email, password) {
  const context = await browser.newContext();
  const page = await context.newPage();
  try {
    await page.goto(base + SIGN_IN_PATH, { waitUntil: "load", timeout: NAVIGATION_TIMEOUT_MS });
    await page.locator(EMAIL_SELECTOR).first().fill(email, { timeout: ACTION_TIMEOUT_MS });
    await page.locator(PASSWORD_SELECTOR).first().fill(password, { timeout: ACTION_TIMEOUT_MS });
    await page.locator(SUBMIT_SELECTOR).first().click({ timeout: ACTION_TIMEOUT_MS });
    await page.waitForURL((url) => !url.pathname.startsWith(SIGN_IN_PATH), {
      timeout: NAVIGATION_TIMEOUT_MS,
    });
    return await context.storageState();
  } catch (err) {
    throw new Error(`sign-in at ${base}${SIGN_IN_PATH} as ${email} failed: ${err.message}`);
  } finally {
    await context.close();
  }
}

async function runAction(page, action) {
  const keys = Object.keys(action);
  if (keys.length !== 1) throw new Error(`malformed action ${JSON.stringify(action)}`);
  const kind = keys[0];
  const arg = action[kind];
  const timeout = ACTION_TIMEOUT_MS;

  switch (kind) {
    case "click":
      return page.locator(arg).first().click({ timeout });
    case "fill": {
      if (!Array.isArray(arg) || arg.length !== 2) throw new Error(`fill needs [selector, text]`);
      return page.locator(arg[0]).first().fill(String(arg[1]), { timeout });
    }
    case "wait":
      return page.locator(arg).first().waitFor({ state: "visible", timeout });
    case "hover":
      return page.locator(arg).first().hover({ timeout });
    case "scroll":
      return page.locator(arg).first().scrollIntoViewIfNeeded({ timeout });
    default:
      throw new Error(`unknown action "${kind}"`);
  }
}

// Paints an opaque overlay in the page background colour over every element
// matching the mask selectors. Hiding the element alone would leave its box
// showing whatever is behind it, so the overlay covers the box outright.
async function applyMasks(page, selectors, theme) {
  if (!selectors || selectors.length === 0) return 0;
  return page.evaluate(
    ({ selectors, theme }) => {
      const transparent = (c) => !c || c === "transparent" || /^rgba\(\s*\d+,\s*\d+,\s*\d+,\s*0\)$/.test(c);
      let bg = getComputedStyle(document.body).backgroundColor;
      if (transparent(bg)) bg = getComputedStyle(document.documentElement).backgroundColor;
      if (transparent(bg)) bg = theme === "dark" ? "#0f172a" : "#f3f4f6";

      let count = 0;
      for (const selector of selectors) {
        for (const el of document.querySelectorAll(selector)) {
          const rect = el.getBoundingClientRect();
          if (rect.width === 0 && rect.height === 0) continue;
          el.style.visibility = "hidden";
          const cover = document.createElement("div");
          cover.setAttribute("data-docs-mask", "");
          Object.assign(cover.style, {
            position: "absolute",
            left: `${rect.left + window.scrollX}px`,
            top: `${rect.top + window.scrollY}px`,
            width: `${rect.width}px`,
            height: `${rect.height}px`,
            backgroundColor: bg,
            zIndex: "2147483647",
            pointerEvents: "none",
          });
          document.body.appendChild(cover);
          count++;
        }
      }
      return count;
    },
    { selectors, theme }
  );
}

async function captureEntry(browser, base, storageState, entry, theme, viewport, outFile, route, mask, hide) {
  const context = await browser.newContext({
    storageState,
    viewport: { width: viewport.width, height: viewport.height },
    deviceScaleFactor: viewport.scale ?? 1,
    colorScheme: theme,
  });
  await context.addInitScript(
    ({ key, theme }) => {
      try {
        window.localStorage.setItem(key, theme);
      } catch {
        // Storage unavailable: the page falls back to the system theme.
      }
    },
    { key: THEME_STORAGE_KEY, theme }
  );

  try {
    const page = await context.newPage();
    page.setDefaultTimeout(ACTION_TIMEOUT_MS);
    await page.goto(base + route, { waitUntil: "load", timeout: NAVIGATION_TIMEOUT_MS });
    // A route the app redirects away from (an unauthenticated session, a row
    // that is not there) still renders *something*, and capturing it would
    // store a picture of the wrong page under the entry's name. The query
    // check catches the quieter version of the same mistake: a LiveView that
    // does not know the parameter canonicalises the URL to its own default —
    // a tab request spelled wrong lands on the first tab and looks fine.
    const landed = new URL(page.url());
    const wanted = new URL(base + route);
    if (landed.pathname !== wanted.pathname) {
      throw new Error(`redirected to ${landed.pathname} (wanted ${wanted.pathname})`);
    }
    for (const [key, value] of wanted.searchParams) {
      if (landed.searchParams.get(key) !== value) {
        throw new Error(
          `${key}=${value} did not stick (the page reads ${key}=${landed.searchParams.get(key) ?? "nothing"})`
        );
      }
    }
    await page.waitForLoadState("networkidle", { timeout: ACTION_TIMEOUT_MS }).catch(() => {});
    if (hide.length > 0) {
      await page.addStyleTag({ content: `${hide.join(", ")} { display: none !important; }` });
    }
    await page.locator("#docs-content, body").first().waitFor({ state: "attached" });
    // Let LiveView finish its websocket join so the page is in its live state.
    await page
      .locator("[data-phx-main].phx-connected")
      .first()
      .waitFor({ state: "attached", timeout: ACTION_TIMEOUT_MS })
      .catch(() => {});

    for (const action of entry.actions ?? []) {
      await runAction(page, action);
    }

    // An action often pushes an event, so let the resulting LiveView patch
    // land before measuring anything: a mask painted over the pre-patch
    // geometry, or a clip resolved to a node the patch replaces, is wasted.
    await page.waitForLoadState("networkidle", { timeout: ACTION_TIMEOUT_MS }).catch(() => {});

    const shoot = async () => {
      await applyMasks(page, mask, theme);
      if (entry.clip === "page" || entry.clip === "viewport") {
        await page.screenshot({
          path: outFile,
          fullPage: entry.clip === "page",
          animations: "disabled",
        });
      } else {
        await page
          .locator(entry.clip)
          .first()
          .screenshot({ path: outFile, animations: "disabled", timeout: ACTION_TIMEOUT_MS });
      }
    };

    try {
      await shoot();
    } catch (err) {
      // A patch that lands between resolving the clip and taking the picture
      // detaches the node. Re-resolve once; a second failure is real.
      if (!/not attached/i.test(err.message)) throw err;
      await page.waitForTimeout(500);
      await shoot();
    }
  } finally {
    await context.close();
  }
}

// --- Comparison -------------------------------------------------------------

function compare(PNG, pixelmatch, capturedFile, storedFile) {
  if (!fs.existsSync(storedFile)) return { status: "new" };

  const captured = PNG.sync.read(fs.readFileSync(capturedFile));
  const stored = PNG.sync.read(fs.readFileSync(storedFile));
  if (captured.width !== stored.width || captured.height !== stored.height) {
    return { status: "changed", percent: 100 };
  }

  const area = captured.width * captured.height;
  const differing = pixelmatch(captured.data, stored.data, null, captured.width, captured.height, {
    threshold: PIXELMATCH_THRESHOLD,
  });
  const percent = (differing / area) * 100;
  return percent > CHANGED_PERCENT ? { status: "changed", percent } : { status: "unchanged", percent };
}

// --- Main -------------------------------------------------------------------

async function main() {
  let opts;
  try {
    opts = parseArgs(process.argv.slice(2));
  } catch (err) {
    if (err instanceof UsageError) {
      process.stderr.write(`capture.mjs: ${err.message}\n\n${USAGE}\n`);
      return EXIT_USAGE;
    }
    throw err;
  }

  if (opts.help) {
    process.stdout.write(USAGE + "\n");
    return EXIT_OK;
  }
  if (!opts.base) {
    process.stderr.write(`capture.mjs: --base is required\n\n${USAGE}\n`);
    return EXIT_USAGE;
  }
  const base = opts.base.replace(/\/+$/, "");

  let manifest;
  try {
    manifest = readManifest(opts.manifest, opts.only);
  } catch (err) {
    process.stderr.write(`capture.mjs: ${err.message}\n`);
    return err instanceof UsageError ? EXIT_USAGE : EXIT_ERROR;
  }
  if (manifest.entries.length === 0) {
    process.stdout.write("no entries to capture\n");
    return EXIT_OK;
  }

  // Dependencies are loaded only now so --help and usage errors never need
  // node_modules.
  let chromium, pixelmatch, PNG;
  try {
    ({ chromium } = await import("playwright"));
    const pixelmatchModule = await import("pixelmatch");
    pixelmatch = pixelmatchModule.default ?? pixelmatchModule;
    const pngModule = await import("pngjs"); // CommonJS: PNG may sit under default
    PNG = pngModule.PNG ?? pngModule.default?.PNG;
    if (typeof pixelmatch !== "function" || !PNG) throw new Error("unexpected module shape");
  } catch (err) {
    process.stderr.write(
      `capture.mjs: cannot load dependencies (${err.message}); run \`npm ci && npx playwright install chromium\` in ${SCRIPT_DIR}\n`
    );
    return EXIT_ERROR;
  }

  const email = process.env.DOCS_ADMIN_EMAIL || DEFAULT_EMAIL;
  const password = process.env.DOCS_ADMIN_PASSWORD || DEFAULT_PASSWORD;

  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "docs-screenshots-"));
  const browser = await chromium.launch({ headless: true });
  let anyChanged = false;
  let anyError = false;

  try {
    let storageState;
    try {
      storageState = await signIn(browser, base, email, password);
    } catch (err) {
      process.stderr.write(`capture.mjs: ${err.message}\n`);
      return EXIT_ERROR;
    }

    let placeholders;
    try {
      placeholders = await resolvePlaceholders(
        browser,
        base,
        storageState,
        manifest.entries.map((e) => e.route),
        manifest.placeholderSpecs,
        opts.vars
      );
    } catch (err) {
      process.stderr.write(`capture.mjs: ${err.message}\n`);
      return EXIT_ERROR;
    }

    for (const entry of manifest.entries) {
      const viewport = { ...manifest.defaults, ...(entry.viewport ?? {}) };
      const mask = [...manifest.commonMask, ...(entry.mask ?? [])];
      const hide = [...manifest.commonHide, ...(entry.hide ?? [])];
      let route;
      try {
        route = substitutePlaceholders(entry.route, placeholders);
      } catch (err) {
        anyError = true;
        process.stdout.write(`${entry.id}: error: ${firstLine(err.message)}\n`);
        continue;
      }
      for (const theme of THEMES) {
        const name = `${entry.id}-${theme}.png`;
        const capturedFile = path.join(tmpDir, name);
        const storedFile = path.join(manifest.imagesDir, name);
        const label = `${entry.id} (${theme})`;

        try {
          await captureEntry(
            browser,
            base,
            storageState,
            entry,
            theme,
            viewport,
            capturedFile,
            route,
            mask,
            hide
          );
        } catch (err) {
          anyError = true;
          process.stdout.write(`${label}: error: ${firstLine(err.message)}\n`);
          continue;
        }

        const result = compare(PNG, pixelmatch, capturedFile, storedFile);
        let line;
        if (result.status === "unchanged") {
          line = `${label}: unchanged`;
        } else {
          anyChanged = true;
          line = result.status === "new" ? `${label}: new` : `${label}: changed (${result.percent.toFixed(1)}%)`;
          if (opts.accept) {
            fs.mkdirSync(manifest.imagesDir, { recursive: true });
            fs.copyFileSync(capturedFile, storedFile);
            line += ` -> accepted ${path.relative(process.cwd(), storedFile)}`;
          }
        }
        process.stdout.write(line + "\n");
      }
    }
  } finally {
    await browser.close();
    if (anyChanged && !opts.accept) {
      process.stdout.write(`captures kept in ${tmpDir} (stored images untouched; re-run with --accept to replace them)\n`);
    } else {
      fs.rmSync(tmpDir, { recursive: true, force: true });
    }
  }

  if (anyError) return EXIT_ERROR;
  return anyChanged ? EXIT_CHANGED : EXIT_OK;
}

function firstLine(text) {
  return String(text).split("\n")[0];
}

main().then(
  (code) => process.exit(code),
  (err) => {
    process.stderr.write(`capture.mjs: ${err.stack || err.message}\n`);
    process.exit(EXIT_ERROR);
  }
);
