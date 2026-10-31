// The pipeline editor's remembered folds as plain functions: no DOM, no
// storage (`pipeline_folds.js`, the PipelineFolds hook, does both). Tested
// on its own with `node --test assets/js/hooks/pipeline_folds_state.test.mjs`.
//
// One localStorage entry per pipeline, under storageKey(pipeline id):
//
//   {
//     cards:   {<step id>: true}, the folded cards;
//     parts:   {<step id>#branch:<n> | #catch:<n> | #otherwise: true},
//              the folded branches, catches and Otherwise lists;
//     toggles: {<step id>|<kind>:<n>: "open" | "closed"}, the disclosures
//              inside a card (kind "meta", "configuration", "advanced"),
//              <n> counting that card's own toggles of the kind from 0
//   }
//
// Only what differs from the editor's first look is kept: a card or part
// opened again, or a toggle put back to its kind's default, is dropped.
// Cards and parts fold on the server, which pushes each change
// (`pipeline_folds`, AlterneraProxyWeb.PipelinesLive.Editor.Folds); the
// toggles fold in the browser, which records them itself.

export const STORAGE_PREFIX = "alternera-pipeline-folds:";

// Configuration opens at first; Id & description and Advanced are closed.
const DEFAULT_OPEN = { configuration: true, meta: false, advanced: false };

export function storageKey(pipelineId) {
  return STORAGE_PREFIX + pipelineId;
}

export function empty() {
  return { cards: {}, parts: {}, toggles: {} };
}

function plainObject(value) {
  return value !== null && typeof value === "object" && !Array.isArray(value);
}

// A stored entry, or the empty state for nothing, junk or a wrong shape.
export function parse(raw) {
  if (typeof raw !== "string") return empty();

  let data;
  try {
    data = JSON.parse(raw);
  } catch (_err) {
    return empty();
  }

  if (!plainObject(data)) return empty();

  const state = empty();
  for (const field of ["cards", "parts"]) {
    if (!plainObject(data[field])) continue;
    for (const [key, value] of Object.entries(data[field])) {
      if (value === true) state[field][key] = true;
    }
  }
  if (plainObject(data.toggles)) {
    for (const [key, value] of Object.entries(data.toggles)) {
      if (value === "open" || value === "closed") state.toggles[key] = value;
    }
  }
  return state;
}

// The entry to store, or null when nothing is left to remember.
export function serialize(state) {
  const none =
    Object.keys(state.cards).length === 0 &&
    Object.keys(state.parts).length === 0 &&
    Object.keys(state.toggles).length === 0;
  return none ? null : JSON.stringify(state);
}

// The server's `pipeline_folds` push ({cards, parts}: fold key → folded?)
// merged into `state`.
export function applyServerFolds(state, payload) {
  const next = { cards: { ...state.cards }, parts: { ...state.parts }, toggles: state.toggles };
  for (const field of ["cards", "parts"]) {
    const changes = payload && plainObject(payload[field]) ? payload[field] : {};
    for (const [key, folded] of Object.entries(changes)) {
      if (folded === true) next[field][key] = true;
      else delete next[field][key];
    }
  }
  return next;
}

// What `restore_folds` sends the server: the folded cards' step ids and
// the folded parts' keys.
export function restorePayload(state) {
  return { cards: Object.keys(state.cards), parts: Object.keys(state.parts) };
}

// A card's toggle by its step id, kind and place among that card's own
// toggles of the kind; null for a card without a step id.
export function toggleKey(stepId, kind, index) {
  if (typeof stepId !== "string" || stepId === "") return null;
  return `${stepId}|${kind}:${index}`;
}

// `state` with the toggle `key` (of `kind`) recorded open or closed.
export function recordToggle(state, key, kind, open) {
  const toggles = { ...state.toggles };
  if (open === (DEFAULT_OPEN[kind] ?? false)) delete toggles[key];
  else toggles[key] = open ? "open" : "closed";
  return { ...state, toggles };
}

// Whether the toggle `key` should be opened (true), closed (false) or left
// as drawn (null).
export function wantedOpen(state, key) {
  const stored = key && state.toggles[key];
  if (stored === "open") return true;
  if (stored === "closed") return false;
  return null;
}
