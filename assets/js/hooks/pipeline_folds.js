// PipelineFolds: remembers per browser, per pipeline, how the pipeline
// editor's step cards were folded, and puts it back when the editor
// mounts. On `#pipeline-steps` (PipelinesLive.Editor.Sections), with the
// pipeline's id in data-pipeline-id; a pipeline not saved yet has none and
// nothing is remembered. What is stored, and under which key, is in
// pipeline_folds_state.js.
//
// Two kinds of fold:
//
//   * a card, a branch, a catch, an Otherwise fold on the server
//     (`toggle_step_collapsed`, `toggle_part_collapsed`,
//     `toggle_otherwise_collapsed`, a section menu's `fold_section`). The
//     server pushes each change as `pipeline_folds`; on mount this hook
//     sends back what it remembers as `restore_folds`.
//   * a disclosure inside a card (Id & description, Configuration,
//     Advanced: a button with data-fold-kind, StepFields.disclosure/1 and
//     section_toggle/1) folds in the browser, with its own phx-click
//     command, whose operations LiveView keeps across patches. This hook
//     records it after a click, folds every one of a kind in a section on
//     a section menu's `rp:pipeline-fold` event ({kind, open}, dispatched
//     on the section's body), and replays a toggle's command when one is
//     drawn whose remembered state differs from the drawn one (at mount, and
//     for a card drawn later). The state is the toggle's aria-expanded,
//     which both commands keep in step.

import * as S from "./pipeline_folds_state.js";

function isOpen(toggle) {
  return toggle.getAttribute("aria-expanded") === "true";
}

export default {
  mounted() {
    this.start();

    this.handleEvent("pipeline_folds", (payload) => {
      if (!this.pipelineId || !payload || payload.pipeline !== this.pipelineId) return;
      this.save(S.applyServerFolds(this.load(), payload));
    });

    this.onFold = (event) => this.foldKind(event.target, event.detail || {});
    this.el.addEventListener("rp:pipeline-fold", this.onFold);

    // This listener runs before LiveView's delegated phx-click handler, so
    // the state is read on the next tick, after the command has flipped
    // aria-expanded.
    this.onClick = (event) => {
      const toggle = event.target.closest("[data-fold-kind]");
      if (!toggle || !this.el.contains(toggle)) return;
      setTimeout(() => this.record([toggle]), 0);
    };
    this.el.addEventListener("click", this.onClick);

    // A card drawn after mount (an added step, an editing session's
    // change, a node moved to a new path) gets its toggles put back too.
    this.observer = new MutationObserver((mutations) => {
      const added = mutations.some((m) =>
        Array.from(m.addedNodes).some(
          (n) => n.nodeType === 1 && (n.matches("[data-fold-kind]") || n.querySelector("[data-fold-kind]")),
        ),
      );
      if (added) this.applyToggles();
    });
    this.observer.observe(this.el, { childList: true, subtree: true });
  },

  // The editor patched in place with another pipeline: start over.
  updated() {
    if ((this.el.dataset.pipelineId || null) !== this.pipelineId) this.start();
  },

  destroyed() {
    this.el.removeEventListener("rp:pipeline-fold", this.onFold);
    this.el.removeEventListener("click", this.onClick);
    if (this.observer) this.observer.disconnect();
  },

  start() {
    this.pipelineId = this.el.dataset.pipelineId || null;
    this.applied = new WeakSet();
    if (!this.pipelineId) return;

    this.applyToggles();

    const payload = S.restorePayload(this.load());
    if (payload.cards.length > 0 || payload.parts.length > 0) {
      this.pushEventTo(this.el, "restore_folds", payload);
    }
  },

  load() {
    if (!this.pipelineId) return S.empty();
    try {
      return S.parse(localStorage.getItem(S.storageKey(this.pipelineId)));
    } catch (err) {
      console.warn("PipelineFolds: could not read the folds of", this.pipelineId, err);
      return S.empty();
    }
  },

  save(state) {
    if (!this.pipelineId) return;
    const key = S.storageKey(this.pipelineId);
    try {
      const raw = S.serialize(state);
      if (raw === null) localStorage.removeItem(key);
      else localStorage.setItem(key, raw);
    } catch (err) {
      console.warn("PipelineFolds: could not store the folds of", this.pipelineId, err);
    }
  },

  // Every toggle inside the editor with its key (S.toggleKey), in one pass:
  // a toggle counts among its own card's toggles of its kind, not those of
  // a card nested in it.
  toggleKeys() {
    const keys = new Map();
    const counts = new Map();
    for (const toggle of this.el.querySelectorAll("[data-fold-kind]")) {
      const card = toggle.closest("[data-pipeline-step]");
      if (!card) continue;
      const kind = toggle.dataset.foldKind;
      const perCard = counts.get(card) || {};
      const index = perCard[kind] || 0;
      perCard[kind] = index + 1;
      counts.set(card, perCard);
      const key = S.toggleKey(card.dataset.stepId, kind, index);
      if (key) keys.set(toggle, key);
    }
    return keys;
  },

  flip(toggle) {
    const command = toggle.getAttribute("phx-click");
    if (command) this.liveSocket.execJS(toggle, command);
  },

  // The toggles drawn since the last pass, put as remembered.
  applyToggles() {
    if (!this.pipelineId) return;
    const state = this.load();
    for (const [toggle, key] of this.toggleKeys()) {
      if (this.applied.has(toggle)) continue;
      this.applied.add(toggle);
      const open = S.wantedOpen(state, key);
      if (open !== null && open !== isOpen(toggle)) this.flip(toggle);
    }
  },

  // A section menu's Collapse or Expand of one kind of toggle.
  foldKind(body, { kind, open }) {
    if (typeof kind !== "string" || typeof open !== "boolean") return;
    const toggles = Array.from(body.querySelectorAll(`[data-fold-kind="${kind}"]`));
    for (const toggle of toggles) {
      if (isOpen(toggle) !== open) this.flip(toggle);
    }
    this.record(toggles);
  },

  record(toggles) {
    if (!this.pipelineId) return;
    const keys = this.toggleKeys();
    let state = this.load();
    for (const toggle of toggles) {
      const key = keys.get(toggle);
      if (key) state = S.recordToggle(state, key, toggle.dataset.foldKind, isOpen(toggle));
    }
    this.save(state);
  },
};
