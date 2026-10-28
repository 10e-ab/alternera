// The stack of modals a browser tab has open on top of each other, as plain
// data: no DOM, no storage. `modal_stack.js` (the ModalStack hook) keeps one
// of these in sessionStorage and renders it as the strip of titles above the
// top modal's heading; these functions are the whole of its logic, so they
// can be tested on their own
// (`node --test assets/js/hooks/modal_stack_state.test.mjs`).
//
// A stack:
//
//   {
//     base:    the URL the first modal opened from; "Close all" goes there,
//     entries: [{key, title, url}], bottom first,
//     current: the key of the modal on screen (null between pages),
//     pending: {kind: "push" | "pop" | "switch", key, at} | null,
//              what the user just did in the modal on screen, for the next
//              modal that mounts (or the page that shows none) to read,
//     frame:   the size its modals share once it has held two or more
//              (`frameSize`), kept until the stack ends, so closing down
//              to one modal leaves that one where it was | null,
//     top:     where its modals' top edge is pinned once it has held two
//              or more, in CSS pixels: the top the first one had, centred,
//              when the second joined (`markPush` carries it), kept until
//              the stack ends like the frame | null,
//     popTarget: {url, at, base?} | null, where to go when a pop lands on a
//              page that shows no stacked modal (a viewer modal closes in
//              place): the modal beneath, or, once the last one is gone,
//              the base (`base: true`)
//   }
//
// A modal joins with its key (one per thing shown: "pipeline:<id>"), a short
// title and its own URL. Only the modal on top is live; the others are their
// URLs, opened again when the user picks them.

import { normalizeTop } from "./modal_pin_state.js";

// How long a pending marker stays good. Long enough for a dirty editor's
// "close?" question to be answered, short enough that a marker left behind
// by a close that never happened does not act on a later, unrelated mount.
export const PENDING_TTL_MS = 60_000;

// How long after a link a page without a modal still waits for one.
export const LATE_MOUNT_MS = 3_000;

export const emptyStack = () => ({
  base: null,
  entries: [],
  current: null,
  pending: null,
  popTarget: null,
  frame: null,
  top: null,
});

// Whatever came out of storage, made into a stack: anything malformed is an
// empty one rather than an exception.
export function normalize(raw) {
  if (!raw || typeof raw !== "object" || !Array.isArray(raw.entries)) {
    return emptyStack();
  }

  const entries = raw.entries.filter(
    (e) => e && typeof e.key === "string" && typeof e.url === "string",
  );

  return {
    base: typeof raw.base === "string" ? raw.base : null,
    entries: entries.map((e) => ({
      key: e.key,
      title: typeof e.title === "string" ? e.title : e.key,
      url: e.url,
      size: typeof e.size === "string" ? e.size : null,
    })),
    current: typeof raw.current === "string" ? raw.current : null,
    pending: raw.pending && typeof raw.pending === "object" ? raw.pending : null,
    popTarget:
      raw.popTarget && typeof raw.popTarget === "object" ? raw.popTarget : null,
    frame: SIZES.includes(raw.frame) ? raw.frame : null,
    top: normalizeTop(raw.top),
  };
}

const fresh = (marker, now) =>
  marker && typeof marker.at === "number" && now - marker.at <= PENDING_TTL_MS;

export const indexOf = (stack, key) =>
  stack.entries.findIndex((e) => e.key === key);

export const has = (stack, key) => indexOf(stack, key) !== -1;

// The entry `key`, with a new url, title and size, in place. The frame
// grows with it: a modal never takes a frame smaller than its own size.
function refresh(stack, entry) {
  const entries = stack.entries.map((e) =>
    e.key === entry.key
      ? { ...e, title: entry.title, url: entry.url, size: entry.size || e.size }
      : e,
  );
  const refreshed = { ...stack, entries };
  return { ...refreshed, frame: stack.frame ? frameSize(refreshed) : null };
}

// The bigger of two `alternera_modal` sizes.
export const bigger = (a, b) => (sizeRank(a) >= sizeRank(b) ? a : b);

// The `alternera_modal` sizes, smallest first ("md" is the default).
export const SIZES = ["sm", "md", "lg", "xl", "2xl", "3xl", "4xl", "full"];

const sizeRank = (size) => {
  const rank = SIZES.indexOf(size);
  return rank === -1 ? SIZES.indexOf("md") : rank;
};

// The size every modal of a stack that has held two or more takes: the
// biggest one's, so the strip and the frame stay where they are when the
// user switches, and when they close all but one. nil for a stack that has
// only ever held one, which keeps its own size.
export function frameSize(stack) {
  if (stack.entries.length < 2 && !stack.frame) return null;

  return stack.entries
    .map((e) => (SIZES.includes(e.size) ? e.size : "md"))
    .reduce(
      (biggest, size) => (sizeRank(size) > sizeRank(biggest) ? size : biggest),
      stack.frame || "sm",
    );
}

// Whether the stack shows its strip: once it has held two or more modals,
// until it ends.
export const stacked = (stack) => stack.entries.length > 1 || stack.frame !== null;

// A new stack, started by a modal opened from a page.
export function start(base, entry) {
  return { ...emptyStack(), base, entries: [entry], current: entry.key };
}

// `entry` goes on top: appended, or moved to the top if it is already in the
// stack (a link back to a modal beneath), never twice.
// The second modal pins the stack at the top the modal it was opened from
// had (`markPush`'s), unless the stack is pinned already.
export function push(stack, entry) {
  const others = stack.entries.filter((e) => e.key !== entry.key);
  const entries = [...others, entry];
  const grown = { ...stack, entries };
  const pendingTop = stack.pending ? normalizeTop(stack.pending.top) : null;
  return {
    ...stack,
    frame: entries.length > 1 ? frameSize(grown) : stack.frame,
    top: stack.top ?? (entries.length > 1 ? pendingTop : null),
    entries,
    current: entry.key,
    pending: null,
    popTarget: null,
  };
}

// `entry` is in the stack and is now the one on screen; its place is kept.
export function switchTo(stack, entry) {
  return { ...refresh(stack, entry), current: entry.key, pending: null, popTarget: null };
}

// `key` leaves the stack. The entry beneath it (or, for the bottom one, the
// one that was above it) is where a page that lands without a modal goes;
// with none left, the base, which `settledWithoutModal` goes to only from
// another page (a modal that moved away from where the stack started).
export function remove(stack, key, now = Date.now()) {
  const index = indexOf(stack, key);
  if (index === -1) return stack;

  const entries = stack.entries.filter((e) => e.key !== key);
  const target = entries[Math.max(0, index - 1)] || null;

  let popTarget = null;
  if (target) popTarget = { url: target.url, at: now };
  else if (stack.base) popTarget = { url: stack.base, at: now, base: true };

  return {
    ...stack,
    entries,
    current: stack.current === key ? null : stack.current,
    popTarget,
  };
}

// The modal `key` now lives at `url`: a link inside it opened another modal
// and sent that one's Close to `url` (`data-stack-home`), so a switch back
// goes there too.
export function relocate(stack, key, url) {
  return {
    ...stack,
    entries: stack.entries.map((e) => (e.key === key ? { ...e, url } : e)),
  };
}

const pathOf = (url) => {
  try {
    return new URL(url, "http://localhost").pathname;
  } catch (_e) {
    return url;
  }
};

// The user is closing the modal `key` (×, Close, Escape, the backdrop).
export const markPop = (stack, key, now = Date.now()) => ({
  ...stack,
  pending: { kind: "pop", key, at: now },
});

// The user followed a link out of the modal `key`, whose panel's top is
// `top` (null when not measured, a phone): where the stack pins if the
// modal that opens makes it two.
export const markPush = (stack, key, now = Date.now(), top = null) => ({
  ...stack,
  pending: { kind: "push", key, at: now, top: normalizeTop(top) },
});

// A stack of two or more that has no top yet (a reload of an older copy, a
// second modal that came by something other than a link) pins at `top`, the
// top its modal on screen has, centred, on its first render.
// Whether an editor is in the stack (a `pipeline:` or `test:` key): its
// modals then sit at the top of the window, as the Workbench's do, instead
// of at a viewer's corner, so the editor gets the height.
export const hasEditor = (stack) =>
  stack.entries.some((e) => e.key.startsWith("pipeline:") || e.key.startsWith("test:"));

export function pinAt(stack, top) {
  if (!stacked(stack) || stack.top !== null) return stack;
  return { ...stack, top: normalizeTop(top) };
}

// The user picked `key` in the strip.
export const markSwitch = (stack, key, now = Date.now()) => ({
  ...stack,
  pending: { kind: "switch", key, at: now },
});

// A stacked modal mounted: `entry` is {key, title, url}, `base` the URL a new
// stack would close back to.
export function mounted(stack, entry, base, now = Date.now()) {
  const pending = fresh(stack.pending, now) ? stack.pending : null;

  if (pending && pending.kind === "push" && stack.entries.length > 0) {
    return push(stack, entry);
  }

  if (pending && pending.kind === "pop") {
    // The pop normally landed in `destroyed` already; this covers a modal
    // that mounted first.
    const popped = pending.key === entry.key ? stack : remove(stack, pending.key, now);
    return has(popped, entry.key) ? switchTo(popped, entry) : push(popped, entry);
  }

  if (has(stack, entry.key)) return switchTo(stack, entry);

  return start(base, entry);
}

// A modal closed (a fresh pop) and the one its Close returned to, `entry`,
// is one the user dropped from the stack with × meanwhile: it must not come
// back. Returns where to go instead, the top of what is left of the stack or,
// with nothing left, its base; null when `entry` is welcome.
export function droppedReturn(stack, entry, now = Date.now()) {
  const pending = fresh(stack.pending, now) ? stack.pending : null;
  if (!pending || pending.kind !== "pop" || pending.key === entry.key) return null;
  if (has(stack, entry.key)) return null;

  const left = stack.entries.filter((e) => e.key !== pending.key);
  if (left.length > 0) return left[left.length - 1].url;
  return stack.base;
}

// `droppedReturn` sent the page on: the popped modal is gone and nothing
// waits for it.
export function forgetPop(stack, now = Date.now()) {
  const pending = fresh(stack.pending, now) ? stack.pending : null;
  const popped = pending && pending.kind === "pop" ? remove(stack, pending.key, now) : stack;
  return { ...popped, pending: null, popTarget: null };
}

// The modal `key` left the page. Only a pop the user asked for changes the
// stack; any other way out (a link, the strip, the navbar) leaves it.
export function destroyed(stack, key, now = Date.now()) {
  const pending = fresh(stack.pending, now) ? stack.pending : null;

  if (pending && pending.kind === "pop" && pending.key === key) {
    return { ...remove(stack, key, now), pending: null };
  }

  return { ...stack, current: stack.current === key ? null : stack.current };
}

// A page finished loading and shows no stacked modal; `current` is its URL.
// Returns `{stack, navigate}`: after a pop with modals left, go to the one
// beneath; after the last one's pop on another page than the base's (a
// modal that moved, as Executions moves to the Pipelines page), go back to
// the base; otherwise the stack is over.
export function settledWithoutModal(stack, now = Date.now(), current = null) {
  const target = fresh(stack.popTarget, now) ? stack.popTarget : null;

  if (target && stack.entries.length > 0) {
    return {
      stack: { ...stack, popTarget: null, pending: null },
      navigate: target.url,
    };
  }

  if (target && target.base && current && pathOf(target.url) !== pathOf(current)) {
    return { stack: emptyStack(), navigate: target.url };
  }

  // A link followed a moment ago may still bring up a modal that renders
  // after the page (one that loads first); anything else means the user
  // left the stack.
  const p = stack.pending;
  if (p && p.kind !== "pop" && typeof p.at === "number" && now - p.at <= LATE_MOUNT_MS) {
    return { stack, navigate: null };
  }

  return { stack: emptyStack(), navigate: null };
}

// The modal `entry` is on screen and may have moved: a patch inside it
// changes its URL, a rename its title. With `loadStartedAt`, a page load
// that began at that time has just finished with the modal still here, so a
// push or switch marked before it was a link that stayed inside this modal
// and is dropped; a pop is kept (a dirty editor may still close).
export function settledWithModal(stack, entry, loadStartedAt = null) {
  if (!has(stack, entry.key)) return stack;

  const p = stack.pending;
  const consumed =
    p && p.kind !== "pop" && loadStartedAt !== null && p.at <= loadStartedAt;

  return {
    ...refresh(stack, entry),
    current: entry.key,
    pending: consumed ? null : p,
  };
}

// "Close all": where to go; the stack is over.
export const closeAll = (stack) => ({
  stack: emptyStack(),
  navigate: stack.base || (stack.entries[0] && stack.entries[0].url) || null,
});

// Whether `url` (a path, or a URL on `origin`) is one of `routes`: the route
// patterns of the LiveView a modal is on, space-separated, as the modal's
// `data-stack-patch` lists them ("/pipelines /pipelines/new
// /pipelines/:id/edit"). A `:name` segment matches any one non-empty
// segment; the query is not looked at. A URL that matches is reached with a
// live patch, which keeps the page mounted; any other with a navigation.
export function servedBy(routes, url, origin = "http://localhost") {
  if (typeof routes !== "string" || typeof url !== "string" || url === "") return false;

  let path;
  try {
    const parsed = new URL(url, origin);
    if (parsed.origin !== new URL(origin).origin) return false;
    path = parsed.pathname;
  } catch (_e) {
    return false;
  }

  const segments = path.split("/");

  return routes
    .split(/\s+/)
    .filter((route) => route.startsWith("/"))
    .some((route) => {
      const parts = route.split("/");
      return (
        parts.length === segments.length &&
        parts.every((part, i) =>
          part.startsWith(":") ? segments[i] !== "" : part === segments[i],
        )
      );
    });
}

// `url` as a path on `origin` (path, query and fragment), or null for
// anything else. The stack's URLs come back from sessionStorage, which only
// this origin's scripts write, but the hook goes to none that is not this
// origin's own page.
export function sameOriginPath(url, origin = "http://localhost") {
  if (typeof url !== "string" || !url.startsWith("/") || url.startsWith("//")) return null;

  try {
    const parsed = new URL(url, origin);
    if (parsed.origin !== new URL(origin).origin) return null;
    return parsed.pathname + parsed.search + parsed.hash;
  } catch (_e) {
    return null;
  }
}
