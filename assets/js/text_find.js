// Find in an element's rendered text, for the find box in its "text" mode
// (`<.editor_find mode="text">`, the EditorFind hook): a body's <pre>, plain
// or colorized into spans by BodyDisplay. Every case-insensitive match is
// painted with the CSS Custom Highlight API (`::highlight(alternera-find-
// match)` and `alternera-find-current` in app.css), so the element's markup
// is never touched: BodyDisplay's innerHTML swaps and LiveView's patches see
// the DOM they wrote. A browser without the API still counts and scrolls.
//
// The two highlights are shared by every box on the page; each finder adds
// and removes only its own ranges.

// The text in lower case, each character kept at its length (as
// lua_editor/find.js does), so an offset in the folded text is the same
// offset in the text.
export function fold(text) {
  return text.replace(/[\s\S]/gu, (ch) => {
    const lower = ch.toLowerCase();
    return lower.length === ch.length ? lower : ch;
  });
}

// Every case-insensitive match of `term` in `text`, as [from, to] offsets,
// non-overlapping, in order.
export function findMatches(text, term) {
  if (!term) return [];
  const haystack = fold(text);
  const needle = fold(term);
  const matches = [];
  for (let at = haystack.indexOf(needle); at !== -1; at = haystack.indexOf(needle, at + needle.length)) {
    matches.push([at, at + needle.length]);
  }
  return matches;
}

// The text node and offset in it that a document offset falls in: `starts`
// holds each node's first offset, ascending. An offset on a boundary belongs
// to the node it starts (`end` false) or the one it ends (`end` true).
export function locate(starts, lengths, offset, end) {
  let lo = 0;
  let hi = starts.length - 1;
  while (lo < hi) {
    const mid = (lo + hi + 1) >> 1;
    const s = starts[mid];
    if (s < offset || (!end && s === offset)) lo = mid;
    else hi = mid - 1;
  }
  // Skip empty nodes a boundary may have landed on.
  while (!end && lo < starts.length - 1 && lengths[lo] === 0) lo++;
  return [lo, offset - starts[lo]];
}

const MATCH = "alternera-find-match";
const CURRENT = "alternera-find-current";

function highlights() {
  if (typeof CSS === "undefined" || !CSS.highlights || typeof Highlight === "undefined") return null;
  let match = CSS.highlights.get(MATCH);
  if (!match) {
    match = new Highlight();
    CSS.highlights.set(MATCH, match);
  }
  let current = CSS.highlights.get(CURRENT);
  if (!current) {
    current = new Highlight();
    // Over the plain matches where both paint.
    current.priority = 1;
    CSS.highlights.set(CURRENT, current);
  }
  return { match, current };
}

// How far to scroll a box so that a rect sits in its middle: 0 when the
// rect is in view already.
export function centreDelta(rect, box) {
  if (rect.top >= box.top && rect.bottom <= box.bottom) return 0;
  return rect.top - box.top - box.height / 2 + rect.height / 2;
}

function scrolls(node) {
  return /(auto|scroll|overlay)/.test(getComputedStyle(node).overflowY) && node.scrollHeight > node.clientHeight;
}

// Brings the rect `at()` measures into view in every scrolling ancestor of
// `el`, innermost first (a Workbench pane, a side panel, a modal), then in
// the page, each only as far as needed.
function revealAround(el, at) {
  const top = document.documentElement;
  for (let node = el.parentElement; node && node !== document.body && node !== top; node = node.parentElement) {
    if (!scrolls(node)) continue;
    const delta = centreDelta(at(), node.getBoundingClientRect());
    if (delta) node.scrollTop += delta;
  }
  const rect = at();
  if (rect.top < 0 || rect.bottom > window.innerHeight) {
    window.scrollBy({ top: rect.top - window.innerHeight / 2 });
  }
}

// Scrolls the range into view: within the element first (a body pane
// scrolls on its own), then whatever holds it.
function reveal(el, range) {
  const rect = range.getBoundingClientRect();
  const box = el.getBoundingClientRect();
  const delta = centreDelta(rect, box);
  if (delta) el.scrollTop += delta;
  if (rect.left < box.left || rect.right > box.right) {
    el.scrollLeft += rect.left - box.left - box.width / 2;
  }
  revealAround(el, () => range.getBoundingClientRect());
}

export class TextFinder {
  // `onFound({total, index})` hears the count after each find, and again
  // when the element's text changes while a term is set. `scrollTo(el,
  // range)` brings the current match into view.
  constructor(targetId, onFound, scrollTo = reveal) {
    this.targetId = targetId;
    this.onFound = onFound;
    this.scrollTo = scrollTo;
    this.term = "";
    this.index = 0;
    this.ranges = [];
    this.el = null;
    this.observer = new MutationObserver(() => this.schedule());
  }

  // Finds `term` and makes match `index` current, scrolled to.
  find(term, index) {
    this.term = term;
    this.attach();
    this.run(index, true);
  }

  // The element is looked up by its id each time: a re-render may have
  // replaced it.
  attach() {
    const el = document.getElementById(this.targetId);
    if (el === this.el) return;
    this.observer.disconnect();
    this.el = el;
    if (el) this.observer.observe(el, { childList: true, subtree: true, characterData: true });
  }

  // A change to the text (Raw, Prettify, a new body): found again on the
  // next frame, the current match kept where it can be, not scrolled to.
  schedule() {
    if (!this.term || this.pending) return;
    this.pending = requestAnimationFrame(() => {
      this.pending = null;
      this.attach();
      this.run(this.index, false);
    });
  }

  run(index, scroll) {
    this.clear();
    const el = this.el;
    if (!el || !this.term) {
      this.index = 0;
      this.onFound({ total: 0, index: 0 });
      return;
    }

    const nodes = [];
    const starts = [];
    const lengths = [];
    let text = "";
    const walker = document.createTreeWalker(el, NodeFilter.SHOW_TEXT);
    for (let node = walker.nextNode(); node; node = walker.nextNode()) {
      nodes.push(node);
      starts.push(text.length);
      lengths.push(node.data.length);
      text += node.data;
    }

    for (const [from, to] of findMatches(text, this.term)) {
      const [a, aOff] = locate(starts, lengths, from, false);
      const [b, bOff] = locate(starts, lengths, to, true);
      const range = document.createRange();
      range.setStart(nodes[a], aOff);
      range.setEnd(nodes[b], bOff);
      this.ranges.push(range);
    }

    const total = this.ranges.length;
    this.index = total ? Math.min(Math.max(index, 0), total - 1) : 0;
    const hl = highlights();
    if (hl) this.ranges.forEach((range, i) => (i === this.index ? hl.current : hl.match).add(range));
    if (scroll && total) this.scrollTo(el, this.ranges[this.index]);
    this.onFound({ total, index: this.index });
  }

  clear() {
    const hl = highlights();
    if (hl) {
      for (const range of this.ranges) {
        hl.match.delete(range);
        hl.current.delete(range);
      }
    }
    this.ranges = [];
  }

  destroy() {
    if (this.pending) cancelAnimationFrame(this.pending);
    this.observer.disconnect();
    this.clear();
  }
}

// What a mirror copies from its textarea so that its text wraps and lines up
// as the textarea's does.
const MIRRORED = [
  "boxSizing", "fontFamily", "fontSize", "fontWeight", "fontStyle", "lineHeight",
  "letterSpacing", "wordSpacing", "tabSize", "textIndent", "textTransform",
  "paddingTop", "paddingRight", "paddingBottom", "paddingLeft",
  "borderTopWidth", "borderRightWidth", "borderBottomWidth", "borderLeftWidth",
];

// The mirror's style for a textarea: its computed `style` copied, laid on
// the textarea's offset box, and the textarea's scrollbar, which takes from
// its text's width, added to the right padding.
export function mirrorStyle(style, textarea) {
  const out = {};
  for (const name of MIRRORED) out[name] = style[name];
  const borders = parseFloat(style.borderLeftWidth) + parseFloat(style.borderRightWidth);
  const scrollbar = Math.max(textarea.offsetWidth - textarea.clientWidth - borders, 0);
  out.paddingRight = `${parseFloat(style.paddingRight) + scrollbar}px`;
  out.left = `${textarea.offsetLeft}px`;
  out.top = `${textarea.offsetTop}px`;
  out.width = `${textarea.offsetWidth}px`;
  out.height = `${textarea.offsetHeight}px`;
  return out;
}

// A textarea this long is synced once typing pauses rather than on the next
// frame: each sync copies the text and finds it all again.
export const LARGE_TEXT = 50_000;
const LARGE_TEXT_DELAY_MS = 150;

// Find in a plain textarea, for the find box in its "textarea" mode. Text in
// a textarea is out of the highlights' reach, so the matches are painted on
// its mirror (`find_mirror/1`, `.alternera-find-mirror`): a layer laid over
// the textarea, holding the same text in the same font, wrap and scroll,
// transparent but for the marks. The mirror is filled only while a term is
// set, and follows the textarea's typing (an input event, as Format sends
// too), scrolling and size. `makeFinder` builds the TextFinder that searches
// the mirror (a test passes its own).
export class TextareaFinder {
  constructor(targetId, onFound, makeFinder = (...args) => new TextFinder(...args)) {
    this.targetId = targetId;
    this.mirrorId = `${targetId}-find-mirror`;
    this.term = "";
    this.textarea = null;
    this.pending = null;
    this.finder = makeFinder(this.mirrorId, onFound, (_el, range) => this.reveal(range));
    this.onInput = () => this.schedule();
    this.onScroll = () => {
      const mirror = this.mirror();
      if (mirror && this.textarea) mirror.scrollTop = this.textarea.scrollTop;
    };
    this.resizer = typeof ResizeObserver === "undefined" ? null : new ResizeObserver(() => this.schedule());
    // A patch sets the textarea's text without an input event (LiveView
    // writes its text node too), or puts another textarea in its place:
    // heard at the wrapper, the mirror's own changes left out.
    this.patches = new MutationObserver((records) => {
      const mirror = this.mirror();
      if (records.every((r) => mirror && mirror.contains(r.target))) return;
      this.schedule();
    });
  }

  // Typing, a resize and a patch each ask for a sync; those that come
  // together make one, on the next frame, or once typing pauses in a long
  // text.
  schedule() {
    if (!this.term || this.pending) return;
    const long = this.textarea && this.textarea.value.length > LARGE_TEXT;
    this.pending = setTimeout(
      () => {
        this.pending = null;
        this.attach();
        this.sync();
      },
      long ? LARGE_TEXT_DELAY_MS : 16,
    );
  }

  // The textarea under the box: when a re-render brought another, the
  // listeners move to it.
  attach() {
    const textarea = document.getElementById(this.targetId);
    if (textarea === this.textarea) return textarea;
    this.detach();
    this.textarea = textarea;
    if (textarea) {
      textarea.addEventListener("input", this.onInput);
      textarea.addEventListener("scroll", this.onScroll);
      if (this.resizer) this.resizer.observe(textarea);
      if (textarea.parentElement) {
        this.patches.observe(textarea.parentElement, { childList: true, subtree: true, characterData: true });
      }
    }
    return textarea;
  }

  detach() {
    if (!this.textarea) return;
    this.textarea.removeEventListener("input", this.onInput);
    this.textarea.removeEventListener("scroll", this.onScroll);
    if (this.resizer) this.resizer.unobserve(this.textarea);
    this.patches.disconnect();
    this.textarea = null;
  }

  mirror() {
    return document.getElementById(this.mirrorId);
  }

  find(term, index) {
    this.term = term;
    this.attach();
    this.sync();
    this.finder.find(term, index);
  }

  // Lays the mirror over the textarea and copies its text, when a term is
  // set; empties and hides it when not. A changed text is found again by the
  // finder's own observer.
  sync() {
    const textarea = this.textarea;
    const mirror = this.mirror();
    if (!mirror) return;
    if (!this.term || !textarea) {
      mirror.hidden = true;
      if (mirror.textContent) mirror.textContent = "";
      return;
    }
    Object.assign(mirror.style, mirrorStyle(getComputedStyle(textarea), textarea));
    mirror.hidden = false;
    // A last empty line takes a line in a textarea; it does in the mirror
    // with a character after it that nothing matches.
    const text = `${textarea.value}\u200b`;
    if (mirror.textContent !== text) mirror.textContent = text;
    mirror.scrollTop = textarea.scrollTop;
  }

  // Scrolls the textarea to the match, the mirror with it, then whatever
  // holds the textarea.
  reveal(range) {
    const textarea = this.textarea;
    const mirror = this.mirror();
    if (!textarea || !mirror) return;
    const rect = range.getBoundingClientRect();
    const box = mirror.getBoundingClientRect();
    const top = rect.top - box.top;
    if (top < 0 || top + rect.height > textarea.clientHeight) {
      textarea.scrollTop += top - textarea.clientHeight / 2 + rect.height / 2;
      mirror.scrollTop = textarea.scrollTop;
    }
    revealAround(textarea, () => range.getBoundingClientRect());
  }

  // The textarea's selection, its first line, for Ctrl/Cmd+F.
  selected() {
    const textarea = document.getElementById(this.targetId);
    if (!textarea || textarea.selectionStart === textarea.selectionEnd) return "";
    return textarea.value.slice(textarea.selectionStart, textarea.selectionEnd).split("\n")[0];
  }

  destroy() {
    if (this.pending) clearTimeout(this.pending);
    this.pending = null;
    this.detach();
    if (this.resizer) this.resizer.disconnect();
    this.finder.destroy();
    this.term = "";
    this.sync();
  }
}
