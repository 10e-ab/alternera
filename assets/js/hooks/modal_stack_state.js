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
//     popTarget: {url, at} | null, where to go when a pop lands on a page
//              that shows no stacked modal (a viewer modal closes in place)
//   }
//
// A modal joins with its key (one per thing shown: "pipeline:<id>"), a short
// title and its own URL. Only the modal on top is live; the others are their
// URLs, opened again when the user picks them.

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
  };
}

const fresh = (marker, now) =>
  marker && typeof marker.at === "number" && now - marker.at <= PENDING_TTL_MS;

export const indexOf = (stack, key) =>
  stack.entries.findIndex((e) => e.key === key);

export const has = (stack, key) => indexOf(stack, key) !== -1;

// The entry `key`, with a new url and title, in place.
function refresh(stack, entry) {
  return {
    ...stack,
    entries: stack.entries.map((e) =>
      e.key === entry.key ? { ...e, title: entry.title, url: entry.url } : e,
    ),
  };
}

// A new stack, started by a modal opened from a page.
// The `reactive_modal` sizes, smallest first ("md" is the default).
export const SIZES = ["sm", "md", "lg", "xl", "2xl", "3xl", "4xl", "full"];

const sizeRank = (size) => {
  const rank = SIZES.indexOf(size);
  return rank === -1 ? SIZES.indexOf("md") : rank;
};

// The size every modal of a stack of two or more takes: the biggest one's,
// so the strip and the frame stay where they are when the user switches.
// nil for a stack of one, which keeps its own size.
export function frameSize(stack) {
  if (stack.entries.length < 2) return null;

  return stack.entries
    .map((e) => (SIZES.includes(e.size) ? e.size : "md"))
    .reduce((biggest, size) => (sizeRank(size) > sizeRank(biggest) ? size : biggest), "sm");
}

export function start(base, entry) {
  return { ...emptyStack(), base, entries: [entry], current: entry.key };
}

// `entry` goes on top: appended, or moved to the top if it is already in the
// stack (a link back to a modal beneath), never twice.
export function push(stack, entry) {
  const others = stack.entries.filter((e) => e.key !== entry.key);
  return {
    ...stack,
    entries: [...others, entry],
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
// one that was above it) is where a page that lands without a modal goes.
export function remove(stack, key, now = Date.now()) {
  const index = indexOf(stack, key);
  if (index === -1) return stack;

  const entries = stack.entries.filter((e) => e.key !== key);
  const target = entries[Math.max(0, index - 1)] || null;

  return {
    ...stack,
    entries,
    current: stack.current === key ? null : stack.current,
    popTarget: target ? { url: target.url, at: now } : null,
  };
}

// The user is closing the modal `key` (×, Close, Escape, the backdrop).
export const markPop = (stack, key, now = Date.now()) => ({
  ...stack,
  pending: { kind: "pop", key, at: now },
});

// The user followed a link out of the modal `key`.
export const markPush = (stack, key, now = Date.now()) => ({
  ...stack,
  pending: { kind: "push", key, at: now },
});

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

// The modal `key` left the page. Only a pop the user asked for changes the
// stack; any other way out (a link, the strip, the navbar) leaves it.
export function destroyed(stack, key, now = Date.now()) {
  const pending = fresh(stack.pending, now) ? stack.pending : null;

  if (pending && pending.kind === "pop" && pending.key === key) {
    return { ...remove(stack, key, now), pending: null };
  }

  return { ...stack, current: stack.current === key ? null : stack.current };
}

// A page finished loading and shows no stacked modal. Returns
// `{stack, navigate}`: after a pop with modals left, go to the one beneath;
// otherwise the stack is over.
export function settledWithoutModal(stack, now = Date.now()) {
  if (fresh(stack.popTarget, now) && stack.entries.length > 0) {
    return {
      stack: { ...stack, popTarget: null, pending: null },
      navigate: stack.popTarget.url,
    };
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
