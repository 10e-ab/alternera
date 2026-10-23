// StepsScrollAnchor: keeps the pipeline editor's steps still while someone
// else changes the draft (PipelinesLive.Editor, a hidden element inside
// #pipeline-editor).
//
// The editor's columns share one scroller (the modal body). When another
// member of the draft (the assistant, a colleague) adds a step or makes one
// taller above what this user is looking at, the cards in view are pushed
// down. The browser's own scroll anchoring does not help: it anchors on the
// first visible element in document order, which is in the details column
// on the left, and that column did not move.
//
// So the hook anchors on the step cards itself. It remembers the first card
// (`[data-node-key]`, in document order, so the innermost card that starts
// in view) whose top is inside the scroller, and that top's offset; when the
// DOM changes or a card changes size, it scrolls by however far that card
// moved. Changes that follow this user's own typing, clicks or keys are left
// alone (a field that grows while typed in pushes what is below it, as
// always); the anchor is only re-read then.

const LOCAL_MS = 800;

// The step cards in a node a patch added or removed, itself included.
function cardsIn(node) {
  if (node.nodeType !== Node.ELEMENT_NODE) return [];
  const cards = Array.from(node.querySelectorAll("[data-node-key]"));
  if (node.matches("[data-node-key]")) cards.unshift(node);
  return cards;
}

function scrollerOf(el) {
  for (let node = el.parentElement; node; node = node.parentElement) {
    const overflow = getComputedStyle(node).overflowY;
    if (overflow === "auto" || overflow === "scroll") return node;
  }
  return document.scrollingElement;
}

export default {
  mounted() {
    this.root = this.el.closest("#pipeline-editor") || this.el.parentElement;
    this.scroller = scrollerOf(this.root);
    this.anchor = null;
    this.lastLocal = 0;
    this.adjusting = false;
    this.frame = null;

    this.onLocal = () => {
      this.lastLocal = Date.now();
    };
    for (const type of ["pointerdown", "keydown", "input", "paste", "drop"]) {
      this.root.addEventListener(type, this.onLocal, true);
    }

    this.onScroll = () => {
      if (this.adjusting) {
        this.adjusting = false;
        return;
      }
      if (this.frame) return;
      this.frame = requestAnimationFrame(() => {
        this.frame = null;
        this.record();
      });
    };
    this.scroller.addEventListener("scroll", this.onScroll, { passive: true });

    this.resizes = new ResizeObserver(() => this.restore());
    this.mutations = new MutationObserver((records) => {
      this.watchCards(records);
      this.restore();
    });
    this.mutations.observe(this.root, { childList: true, subtree: true, characterData: true });
    for (const card of this.cards()) this.resizes.observe(card);
    this.record();
  },

  destroyed() {
    for (const type of ["pointerdown", "keydown", "input", "paste", "drop"]) {
      this.root.removeEventListener(type, this.onLocal, true);
    }
    this.scroller.removeEventListener("scroll", this.onScroll);
    if (this.frame) cancelAnimationFrame(this.frame);
    this.resizes.disconnect();
    this.mutations.disconnect();
  },

  cards() {
    return this.root.querySelectorAll("[data-node-key]");
  },

  // Only the cards a patch added or removed: a keystroke's patch touches
  // none, so a long pipeline is not walked on every one.
  watchCards(records) {
    for (const record of records) {
      for (const node of record.addedNodes) {
        for (const card of cardsIn(node)) this.resizes.observe(card);
      }
      for (const node of record.removedNodes) {
        for (const card of cardsIn(node)) this.resizes.unobserve(card);
      }
    }
  },

  top() {
    return this.scroller === document.scrollingElement
      ? 0
      : this.scroller.getBoundingClientRect().top;
  },

  record() {
    const top = this.top();
    const bottom = top + this.scroller.clientHeight;
    this.anchor = null;

    for (const card of this.cards()) {
      const rect = card.getBoundingClientRect();
      if (rect.height === 0) continue;
      if (rect.top >= top && rect.top < bottom) {
        this.anchor = { key: card.dataset.nodeKey, offset: rect.top - top };
        return;
      }
    }
  },

  restore() {
    const anchor = this.anchor;
    if (!anchor || Date.now() - this.lastLocal < LOCAL_MS) {
      this.record();
      return;
    }

    let card = null;
    try {
      card = this.root.querySelector(`[data-node-key="${CSS.escape(anchor.key)}"]`);
    } catch (_e) {
      card = null;
    }

    if (card) {
      const rect = card.getBoundingClientRect();
      const delta = rect.top - this.top() - anchor.offset;
      if (rect.height > 0 && Math.abs(delta) >= 1) {
        this.adjusting = true;
        this.scroller.scrollTop += delta;
      }
    }

    this.record();
  },
};
