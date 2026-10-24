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

/**
 * ResizableTable hook for drag-to-resize table columns
 *
 * Usage: Add phx-hook="ResizableTable" to a table element with data-table-id="unique-id"
 * Column headers should have data-col-id="column-name" attribute
 * Resize handles should have data-resize-handle="column-name" attribute
 * Reset button should have class="reset-column-widths"
 */
const ResizableTable = {
  mounted() {
    this.tableId = this.el.dataset.tableId;

    if (!this.tableId) {
      console.warn('ResizableTable: data-table-id is required');
      return;
    }

    this.storageKey = `table_column_widths_${this.tableId}`;
    this.resizing = null;
    this.minWidth = 20;
    this.columnWidths = {}; // In-memory cache of column widths

    // Create a <style> element for column widths - this automatically applies to new rows
    this.styleElement = document.createElement('style');
    this.styleElement.id = `resizable-table-styles-${this.tableId}`;
    document.head.appendChild(this.styleElement);

    // Bind handlers for cleanup
    this.boundMouseMove = this.handleMouseMove.bind(this);
    this.boundMouseUp = this.handleMouseUp.bind(this);

    // Load saved widths and apply via CSS, attach event handlers
    this.loadSavedWidths();
    this.scrubGrowColumnWidths();
    this.applyColumnWidthsCSS();
    this.attachResizeHandlers();
    this.attachResetButton();
  },

  updated() {
    // Re-attach handlers after LiveView updates (CSS already applies to new rows)
    this.attachResizeHandlers();
    this.attachResetButton();
  },

  destroyed() {
    document.removeEventListener('mousemove', this.boundMouseMove);
    document.removeEventListener('mouseup', this.boundMouseUp);
    // Remove the style element
    if (this.styleElement && this.styleElement.parentNode) {
      this.styleElement.parentNode.removeChild(this.styleElement);
    }
  },

  attachResizeHandlers() {
    // Support both table-based (thead) and div-based structures
    const handles = this.el.querySelectorAll('[data-resize-handle]');

    handles.forEach(handle => {
      if (handle.dataset.resizeAttached) return;
      handle.dataset.resizeAttached = 'true';

      const colId = handle.dataset.resizeHandle;
      const header = handle.closest('[data-col-id]');

      handle.addEventListener('mousedown', (e) => {
        e.preventDefault();
        e.stopPropagation();
        this.startResize(e, header, handle);
      });

      handle.addEventListener('dblclick', (e) => {
        e.preventDefault();
        e.stopPropagation();
        this.autoFitColumn(colId);
      });
    });
  },

  attachResetButton() {
    const btn = this.el.querySelector('.reset-column-widths');
    if (!btn || btn.dataset.resetAttached) return;
    btn.dataset.resetAttached = 'true';

    btn.addEventListener('click', (e) => {
      e.preventDefault();
      e.stopPropagation();
      this.resetWidths();
    });
  },

  startResize(e, header, handle) {
    const colId = header.dataset.colId;

    // Lock all column widths on first resize to prevent flex interference
    if (Object.keys(this.columnWidths).length === 0) {
      this.lockAllColumnWidths();
    }

    this.resizing = {
      header: header,
      handle: handle,
      colId: colId,
      startX: e.clientX,
      startWidth: header.offsetWidth
    };

    handle.classList.add('resizing');
    this.el.style.cursor = 'col-resize';
    this.el.style.userSelect = 'none';

    document.addEventListener('mousemove', this.boundMouseMove);
    document.addEventListener('mouseup', this.boundMouseUp);
  },

  lockAllColumnWidths() {
    // Capture current widths of all columns to prevent flex from interfering
    // Support both table-based (thead) and div-based structures - take first occurrence of each col-id
    const headers = this.el.querySelectorAll('[data-col-id]');
    headers.forEach(header => {
      const colId = header.dataset.colId;
      // A column that is not showing (hidden by a responsive class) has no
      // width to keep; locking it at 0 would leave it 0 wide once it shows.
      if (header.offsetWidth === 0) return;
      // Leave flex-grow columns (e.g. the URL column) flexible: freezing one
      // at its current pixel width bakes a viewport-dependent value into
      // localStorage, which overflows the row on narrower windows and pushes
      // the trailing columns off-screen. A grow column still gets locked when
      // the user drags ITS handle (handleMouseMove writes it explicitly) —
      // and it keeps absorbing the slack when other columns are resized.
      if (this.isGrowColumn(header)) return;
      if (!this.columnWidths[colId]) {
        this.columnWidths[colId] = header.offsetWidth;
      }
    });
    this.applyColumnWidthsCSS();
  },

  isGrowColumn(header) {
    return parseFloat(getComputedStyle(header).flexGrow || '0') > 0;
  },

  // Drop persisted widths for flex-grow columns. Older versions of this hook
  // locked them via lockAllColumnWidths, so a stale pixel width captured on a
  // wide window could persist and break the layout on every later visit.
  // Runs at mount BEFORE applyColumnWidthsCSS, so computed flex-grow still
  // reflects the column's classes rather than a previously injected lock.
  scrubGrowColumnWidths() {
    Object.keys(this.columnWidths).forEach(colId => {
      const header = this.el.querySelector(`[data-col-id="${CSS.escape(colId)}"]`);
      if (header && this.isGrowColumn(header)) {
        delete this.columnWidths[colId];
      }
    });
  },

  handleMouseMove(e) {
    if (!this.resizing) return;

    const delta = e.clientX - this.resizing.startX;
    const newWidth = Math.max(this.minWidth, this.resizing.startWidth + delta);

    // Update in-memory cache and apply via CSS
    this.columnWidths[this.resizing.colId] = newWidth;
    this.applyColumnWidthsCSS();
  },

  handleMouseUp() {
    if (!this.resizing) return;

    // Save the final width to localStorage
    this.saveColumnWidths();

    this.resizing.handle.classList.remove('resizing');
    this.el.style.cursor = '';
    this.el.style.userSelect = '';

    document.removeEventListener('mousemove', this.boundMouseMove);
    document.removeEventListener('mouseup', this.boundMouseUp);
    swallowNextClick();

    this.resizing = null;
  },

  applyColumnWidthsCSS() {
    // Generate CSS rules for all column widths
    // Once any column is resized, ALL columns get fixed widths to prevent flex interference
    const tableSelector = `#${CSS.escape(this.el.id)}`;
    let css = '';

    Object.entries(this.columnWidths).forEach(([colId, width]) => {
      css += `
        ${tableSelector} [data-col-id="${colId}"] {
          width: ${width}px !important;
          min-width: ${width}px !important;
          max-width: ${width}px !important;
          flex: none !important;
        }
      `;
    });

    this.styleElement.textContent = css;
  },

  saveColumnWidths() {
    try {
      localStorage.setItem(this.storageKey, JSON.stringify(this.columnWidths));
    } catch (e) {
      console.warn('ResizableTable: Failed to save column widths', e);
    }
  },

  loadSavedWidths() {
    try {
      this.columnWidths = JSON.parse(localStorage.getItem(this.storageKey) || '{}');
    } catch (e) {
      console.warn('ResizableTable: Failed to load saved widths', e);
      this.columnWidths = {};
    }
  },

  autoFitColumn(colId) {
    const cells = this.el.querySelectorAll(`[data-col-id="${colId}"]`);
    if (cells.length === 0) return;

    // Temporarily remove CSS constraints by clearing style element
    const savedCSS = this.styleElement.textContent;
    this.styleElement.textContent = '';

    let maxWidth = this.minWidth;

    cells.forEach(cell => {
      // Find elements with truncate class and temporarily remove overflow constraints
      const truncatedElements = cell.querySelectorAll('.truncate, [class*="truncate"]');
      const savedStyles = [];

      truncatedElements.forEach(el => {
        savedStyles.push({
          el: el,
          overflow: el.style.overflow,
          textOverflow: el.style.textOverflow,
          whiteSpace: el.style.whiteSpace,
          maxWidth: el.style.maxWidth
        });
        el.style.overflow = 'visible';
        el.style.textOverflow = 'clip';
        el.style.whiteSpace = 'nowrap';
        el.style.maxWidth = 'none';
      });

      // Also check for overflow on the cell itself
      const cellOverflow = cell.style.overflow;
      cell.style.overflow = 'visible';

      const naturalWidth = cell.scrollWidth;
      maxWidth = Math.max(maxWidth, naturalWidth + 16);

      // Restore original styles
      cell.style.overflow = cellOverflow;
      savedStyles.forEach(saved => {
        saved.el.style.overflow = saved.overflow;
        saved.el.style.textOverflow = saved.textOverflow;
        saved.el.style.whiteSpace = saved.whiteSpace;
        saved.el.style.maxWidth = saved.maxWidth;
      });
    });

    // Restore CSS and update with new width
    this.columnWidths[colId] = maxWidth;
    this.applyColumnWidthsCSS();
    this.saveColumnWidths();
  },

  resetWidths() {
    try {
      localStorage.removeItem(this.storageKey);
      this.columnWidths = {};
      this.styleElement.textContent = '';
    } catch (e) {
      console.warn('ResizableTable: Failed to reset widths', e);
    }
  }
};

export default ResizableTable;
