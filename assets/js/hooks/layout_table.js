/**
 * LayoutTable hook: the Search results table's column layout and widths.
 *
 * Used instead of ResizableTable when the table has data-widths-event (only
 * the Search page). Everything is CSS written into one <style> element, on
 * the cells' data-col-id, so nothing here touches the (streamed) rows:
 *
 * - data-layout, when present, is the table layout as JSON:
 *   {columns: [{key, width, display}], hidden: [key], fit, fill}. The shown
 *   columns get an `order` and their `display` forced, the others
 *   `display: none`. Without it the columns are the template's own.
 * - Widths. The stored widths ("desired") are the layout's; the built-in
 *   columns (no data-layout) have none, and a width set on them is pushed to
 *   the server, which makes them an unsaved layout. One column fills the
 *   width the others leave (the layout's `fill`, none when it is null;
 *   without a layout, the columns whose classes make them grow): its width
 *   (FILL_MIN unless sized) is its minimum and it grows into what is left.
 *   Dragged narrower than that, it gives the room to the others, in
 *   proportion, and they are stored widened, so it stays as dragged.
 *   Under `fit: "window"` (the default) the table fits the window: every
 *   column shrinks by one factor down to a floor (its header label, at most
 *   LABEL_CAP and at least COL_FLOOR; FILL_FLOOR for the fill); a drag
 *   widens one column at the
 *   others' expense, up to what their floors leave, and stores the widths
 *   on screen for every column, so the drop looks the same and the layout
 *   scales as one on other windows. Only when every column is at its floor
 *   does the table overflow, and then a stored width is kept. Under
 *   `fit: "scroll"` every column keeps its width and a drag stores just
 *   that column's. An overflowing table widens its inner box, so the rows
 *   and header extend and the wrapper scrolls, and its first column stays
 *   in view (sticky). The reset button clears every stored width.
 * - The widths are pushed with data-widths-event after a drag, an auto-fit
 *   or a reset, and on mount. Nothing is kept in the browser.
 *
 * The widths are recomputed when the table's width changes (ResizeObserver)
 * and when data-layout does.
 */
// The fill column's width unless sized, and the narrowest it is shrunk to.
const FILL_MIN = 160;
const FILL_FLOOR = 120;
// The narrowest a column is shrunk to: its header label when that is short,
// else LABEL_CAP with the label clipped, never below COL_FLOOR. Low on
// purpose: "fit to window" should fit a dozen columns or more before the
// table has to scroll.
const COL_FLOOR = 48;
const LABEL_CAP = 72;
const GROW_DEFAULT = 240;
const DRAG_MIN = 20;
// The widest width the server stores (TableLayouts, NormalizeLayoutColumns).
const MAX_WIDTH = 4000;

const clampWidth = (px) => Math.min(MAX_WIDTH, Math.max(DRAG_MIN, Math.round(px)));

const esc = (key) => CSS.escape(key);

// The browser fires a click after the mouseup that ends a drag, on the handle
// or the header around it, and the header's phx-click would sort the column.
// LiveView listens for clicks on window in the bubble phase, so a capturing
// window listener sees the click first and stops it. Dropped on the next tick
// in case no click follows (released outside the window or off the header).
function swallowNextClick() {
  const swallow = (e) => {
    e.preventDefault();
    e.stopPropagation();
  };
  window.addEventListener('click', swallow, { capture: true, once: true });
  setTimeout(() => window.removeEventListener('click', swallow, { capture: true }), 0);
}

const LayoutTable = {
  mounted() {
    this.tableId = this.el.dataset.tableId;
    this.resizing = null;
    this.shown = [];

    this.styleElement = document.createElement('style');
    this.styleElement.id = `layout-table-styles-${this.tableId}`;
    document.head.appendChild(this.styleElement);

    this.boundMouseMove = this.handleMouseMove.bind(this);
    this.boundMouseUp = this.handleMouseUp.bind(this);

    this.readLayout();
    this.loadDesired();
    this.render();
    this.attachHandlers();
    this.pushWidths();

    this.lastWidth = this.el.clientWidth;
    this.resizeObserver = new ResizeObserver(() => {
      const width = this.el.clientWidth;
      if (width === this.lastWidth || this.resizing) return;
      this.lastWidth = width;
      cancelAnimationFrame(this.frame);
      this.frame = requestAnimationFrame(() => this.render());
    });
    this.resizeObserver.observe(this.el);
  },

  updated() {
    if ((this.el.dataset.layout || null) !== this.layoutRaw) {
      this.readLayout();
      this.loadDesired();
      this.render();
    }
    this.attachHandlers();
  },

  destroyed() {
    cancelAnimationFrame(this.frame);
    if (this.resizeObserver) this.resizeObserver.disconnect();
    document.removeEventListener('mousemove', this.boundMouseMove);
    document.removeEventListener('mouseup', this.boundMouseUp);
    if (this.styleElement && this.styleElement.parentNode) {
      this.styleElement.parentNode.removeChild(this.styleElement);
    }
  },

  // -- state --

  readLayout() {
    this.layoutRaw = this.el.dataset.layout || null;
    this.layout = null;
    if (!this.layoutRaw) return;
    try {
      this.layout = JSON.parse(this.layoutRaw);
    } catch (e) {
      console.warn('LayoutTable: Failed to parse data-layout', e);
    }
  },

  fit() {
    return (this.layout && this.layout.fit) || 'window';
  },

  // The built-in columns (no data-layout) have no stored widths: a width
  // set on them goes to the server, which turns them into an unsaved layout
  // and sends data-layout back.
  loadDesired() {
    this.desired = {};
    if (!this.layout) return;
    (this.layout.columns || []).forEach(col => {
      if (col.width) this.desired[col.key] = col.width;
    });
  },

  save() {
    this.pushWidths();
  },

  // On the built-in columns the push also names the columns showing, in
  // order: the template hides some below a breakpoint, and the layout an
  // edit turns them into keeps only what was on screen.
  pushWidths() {
    const event = this.el.dataset.widthsEvent;
    if (!event) return;
    const widths = {};
    Object.entries(this.desired).forEach(([key, width]) => {
      widths[key] = clampWidth(width);
    });
    const payload = { widths: widths };
    if (!this.layout) payload.shown = this.shown.map(col => col.key);
    this.lastShown = payload.shown ? payload.shown.join(',') : null;
    this.pushEvent(event, payload);
  },

  // -- rendering --

  // Measure with only the layout's order/display applied (no widths), then
  // write the widths on top.
  render() {
    this.base = this.baseCSS();
    this.styleElement.textContent = this.base;
    this.measure();
    this.styleElement.textContent = this.base + this.widthCSS();

    // A resize that hides or shows built-in columns tells the server, so an
    // edit made next starts from what is on screen.
    if (!this.layout && this.lastShown !== undefined &&
        this.shown.map(col => col.key).join(',') !== this.lastShown) {
      this.pushWidths();
    }
  },

  selector() {
    return `#${esc(this.el.id)}`;
  },

  baseCSS() {
    if (!this.layout) return '';
    const t = this.selector();
    let css = '';
    // The chevron slot keeps order 0, in front of every column.
    (this.layout.columns || []).forEach((col, index) => {
      css += `${t} [data-col-id="${esc(col.key)}"] { order: ${index + 1}; ` +
        `display: ${col.display === 'flex' ? 'flex' : 'block'} !important; }\n`;
    });
    (this.layout.hidden || []).forEach(key => {
      css += `${t} [data-col-id="${esc(key)}"] { display: none !important; }\n`;
    });
    return css;
  },

  measure() {
    const headers = Array.from(this.el.querySelectorAll('.alternera-table-head > [data-col-id]'));
    this.shown = [];

    headers.forEach(header => {
      if (header.offsetWidth === 0) return;
      const key = header.dataset.colId;
      const grows = parseFloat(getComputedStyle(header).flexGrow || '0') > 0;
      const fill = this.layout ? key === this.layout.fill : grows;

      // The label box (name, zone, sort arrow) as wide as it would be with
      // the name unclipped: the name truncates once the column is narrower.
      const label = header.querySelector('span');
      const name = header.querySelector('[data-col-label]');
      const labelWidth = label
        ? label.offsetWidth + (name ? name.scrollWidth - name.clientWidth : 0) + 32
        : COL_FLOOR;
      this.shown.push({
        key: key,
        fill: fill,
        natural: fill ? FILL_MIN : grows ? GROW_DEFAULT : header.offsetWidth,
        floor: fill ? FILL_FLOOR : Math.max(COL_FLOOR, Math.min(labelWidth, LABEL_CAP))
      });
    });

    // The visual order: the layout's, else the template's.
    if (this.layout) {
      const order = (this.layout.columns || []).map(col => col.key);
      this.shown.sort((a, b) => order.indexOf(a.key) - order.indexOf(b.key));
    }

    // Rows carry the expand chevron before their cells, and header and rows
    // keep padding at their end for the reset button or a row's action.
    // Its width counts with its negative margin; the header carries a spacer
    // of the same size, so header and row cells line up.
    const chevron = this.el.querySelector('.alternera-head-chevron-spacer');
    let chevronWidth = 0;
    if (chevron) {
      const style = getComputedStyle(chevron);
      chevronWidth = chevron.offsetWidth + parseFloat(style.marginLeft) + parseFloat(style.marginRight);
    }
    const head = this.el.querySelector('.alternera-table-head');
    const gutter = head ? parseFloat(getComputedStyle(head).paddingRight) || 0 : 0;
    this.chrome = gutter + chevronWidth;
    this.width = this.el.clientWidth;
  },

  // The widths of the shown columns for the stored widths `desired`, with
  // `dragged` ({key, px}, optional) held at px. `widths` are the CSS widths,
  // `total` their sum; `exhausted` is true when every column but the
  // dragged one is at its floor and the table still does not fit.
  //
  // Under `fit: "window"` the table fits the window: every column (stored
  // width or natural) shrinks by one factor, down to its floor, and the fill
  // column grows into whatever is left over. Only when they are all at their
  // floor does the table overflow, and then a column with a stored width
  // keeps it (shrinking buys nothing; a drag there would snap back). Under
  // "scroll" every column keeps its width.
  layoutWidths(desired, dragged = null) {
    const avail = this.width - this.chrome;
    const isDragged = col => !!dragged && col.key === dragged.key;
    const want = col => isDragged(col) ? dragged.px : (desired[col.key] || col.natural);
    // Never below its floor (measure()), nor below its own width if that is
    // narrower.
    const floor = col => Math.min(col.floor, want(col));

    const shrinking = this.shown.filter(col => !isDragged(col));
    const draggedWidth = this.shown.filter(isDragged).reduce((sum, col) => sum + want(col), 0);

    // One factor for every shrinking column. A column the factor would take
    // below its floor is held at the floor instead, and the factor is worked
    // out again over the others with the room that is left.
    let scale = 1;
    const pinned = new Set();
    if (this.fit() === 'window') {
      for (let pass = 0; pass <= shrinking.length; pass++) {
        const free = shrinking.filter(col => !pinned.has(col.key));
        const pinnedWidth = shrinking
          .filter(col => pinned.has(col.key))
          .reduce((sum, col) => sum + floor(col), 0);
        const freeWant = free.reduce((sum, col) => sum + want(col), 0);
        const room = avail - draggedWidth - pinnedWidth;
        scale = freeWant > room && freeWant > 0 ? Math.max(0, room / freeWant) : 1;
        const newlyPinned = free.filter(col => want(col) * scale < floor(col));
        if (newlyPinned.length === 0) break;
        newlyPinned.forEach(col => pinned.add(col.key));
      }
    }
    const exhausted = shrinking.length > 0 && shrinking.every(col => pinned.has(col.key));

    const widths = {};
    let total = 0;
    this.shown.forEach(col => {
      let width;
      if (isDragged(col)) width = want(col);
      else if (exhausted && desired[col.key]) width = Math.max(floor(col), want(col));
      else if (pinned.has(col.key)) width = floor(col);
      else width = Math.round(want(col) * scale);
      widths[col.key] = width;
      total += width;
    });

    // The fill column dragged narrower than the room it would fill: the room
    // it gives up goes to the other columns, in proportion to their widths,
    // so it stays as dragged. Without this it grew straight back into that
    // room on the drop, and the column could only ever be made wider.
    const fillDragged = this.shown.some(col => col.fill && isDragged(col));
    let regrown = false;
    if (fillDragged && total < avail) {
      const others = this.shown.filter(col => !isDragged(col));
      const othersTotal = others.reduce((sum, col) => sum + widths[col.key], 0);
      if (othersTotal > 0) {
        const factor = (avail - draggedWidth) / othersTotal;
        let given = 0;
        others.forEach((col, index) => {
          // The last one takes what rounding leaves, so the row fits exactly.
          const width = index === others.length - 1 ?
            avail - draggedWidth - given :
            Math.round(widths[col.key] * factor);
          widths[col.key] = width;
          given += width;
        });
        total = avail;
        regrown = true;
      }
    }

    return { widths, total, avail, exhausted, regrown };
  },

  // The widest `key` can be dragged to under "window": what the others
  // leave at their floors. Unbounded when they already fill the window
  // (the table scrolls anyway) and under "scroll".
  maxDragWidth(key) {
    if (this.fit() !== 'window') return Infinity;
    const others = this.shown.filter(col => col.key !== key)
      .reduce((sum, col) => sum + Math.min(col.floor, this.desired[col.key] || col.natural), 0);
    const room = this.width - this.chrome - others;
    const column = this.shown.find(col => col.key === key);
    return column && room > column.floor ? room : Infinity;
  },

  // Stores a width set by a drag or an auto-fit. Under "window", while the
  // table fits, the widths on screen are stored for every column (the
  // others narrowed to make room; the fill column its minimum as drawn, the
  // room left over still its), so the table looks the same after the drop
  // and scales as one on other windows. The same goes, under either fit,
  // for the fill column dragged narrower: the others were widened into the
  // room it gave up. Otherwise only this column's width is stored.
  commitWidth(key, px) {
    px = clampWidth(Math.min(px, this.maxDragWidth(key)));
    const { widths, exhausted, regrown } = this.layoutWidths(this.desired, { key, px });

    if ((this.fit() === 'window' && !exhausted) || regrown) {
      this.shown.forEach(col => {
        if (col.key !== key) this.desired[col.key] = clampWidth(widths[col.key]);
      });
    }
    this.desired[key] = px;
  },

  widthCSS() {
    // Not laid out yet (a hidden container): nothing to fit to.
    if (!this.width) return '';

    const t = this.selector();
    const dragged = this.resizing ? { key: this.resizing.key, px: this.resizing.px } : null;
    const { widths, total, avail } = this.layoutWidths(this.desired, dragged);
    let css = '';

    this.shown.forEach(col => {
      const width = widths[col.key];
      // The fill column grows into what is left, except while it is dragged:
      // then it is drawn at exactly the dragged width.
      const grows = col.fill && !(dragged && dragged.key === col.key);
      css += grows ?
        `${t} [data-col-id="${esc(col.key)}"] { flex: 1 0 ${width}px !important; width: ${width}px !important; ` +
          `min-width: ${width}px !important; max-width: none !important; }\n` :
        `${t} [data-col-id="${esc(col.key)}"] { width: ${width}px !important; ` +
          `min-width: ${width}px !important; max-width: ${width}px !important; flex: none !important; }\n`;
    });

    if (total > avail + 1 && this.shown.length > 0) {
      const first = esc(this.shown[0].key);
      css += `${t} .alternera-table-inner { min-width: ${total + this.chrome}px; }\n` +
        `${t} [data-col-id="${first}"] { position: sticky; left: 0; z-index: 2; ` +
        `background-color: var(--alternera-sticky-row-bg); }\n` +
        `${t} .alternera-table-head > [data-col-id="${first}"] { background-color: var(--alternera-sticky-head-bg); }\n`;
    }

    return css;
  },

  // -- interaction --

  attachHandlers() {
    this.el.querySelectorAll('[data-resize-handle]').forEach(handle => {
      if (handle.dataset.resizeAttached) return;
      handle.dataset.resizeAttached = 'true';
      const key = handle.dataset.resizeHandle;

      handle.addEventListener('mousedown', (e) => {
        e.preventDefault();
        e.stopPropagation();
        this.startResize(e, handle.closest('[data-col-id]'), handle);
      });

      handle.addEventListener('dblclick', (e) => {
        e.preventDefault();
        e.stopPropagation();
        this.autoFit(key);
      });
    });

    const reset = this.el.querySelector('.reset-column-widths');
    if (reset && !reset.dataset.resetAttached) {
      reset.dataset.resetAttached = 'true';
      reset.addEventListener('click', (e) => {
        e.preventDefault();
        e.stopPropagation();
        this.desired = {};
        this.save();
        this.render();
      });
    }
  },

  startResize(e, header, handle) {
    this.resizing = {
      key: header.dataset.colId,
      handle: handle,
      startX: e.clientX,
      startWidth: header.offsetWidth,
      px: header.offsetWidth
    };
    handle.classList.add('resizing');
    this.el.style.cursor = 'col-resize';
    this.el.style.userSelect = 'none';
    document.addEventListener('mousemove', this.boundMouseMove);
    document.addEventListener('mouseup', this.boundMouseUp);
  },

  handleMouseMove(e) {
    if (!this.resizing) return;
    const delta = e.clientX - this.resizing.startX;
    this.resizing.px = clampWidth(Math.min(this.resizing.startWidth + delta, this.maxDragWidth(this.resizing.key)));
    this.styleElement.textContent = this.base + this.widthCSS();
  },

  handleMouseUp() {
    if (!this.resizing) return;
    const { key, px, handle } = this.resizing;
    this.resizing = null;

    this.commitWidth(key, px);

    handle.classList.remove('resizing');
    this.el.style.cursor = '';
    this.el.style.userSelect = '';
    document.removeEventListener('mousemove', this.boundMouseMove);
    document.removeEventListener('mouseup', this.boundMouseUp);
    swallowNextClick();

    this.save();
    this.render();
  },

  // The width the column's widest cell needs, measured with the width rules
  // off and the truncating elements unclipped.
  autoFit(key) {
    const cells = this.el.querySelectorAll(`[data-col-id="${esc(key)}"]`);
    if (cells.length === 0) return;

    this.styleElement.textContent = this.base;
    let widest = DRAG_MIN;

    cells.forEach(cell => {
      const clipped = cell.querySelectorAll('.truncate, [class*="truncate"]');
      const saved = [];
      clipped.forEach(el => {
        saved.push([el, el.style.overflow, el.style.textOverflow, el.style.whiteSpace, el.style.maxWidth]);
        el.style.overflow = 'visible';
        el.style.textOverflow = 'clip';
        el.style.whiteSpace = 'nowrap';
        el.style.maxWidth = 'none';
      });
      const overflow = cell.style.overflow;
      cell.style.overflow = 'visible';
      widest = Math.max(widest, cell.scrollWidth + 16);
      cell.style.overflow = overflow;
      saved.forEach(([el, o, t, w, m]) => {
        el.style.overflow = o;
        el.style.textOverflow = t;
        el.style.whiteSpace = w;
        el.style.maxWidth = m;
      });
    });

    this.commitWidth(key, widest);
    this.save();
    this.render();
  }
};

export default LayoutTable;
