/**
 * VariableInput hook for autocomplete dropdown on {{VARIABLE}} syntax
 */
const VariableInput = {
  mounted() {
    this.input = this.el.querySelector('input');
    this.dropdown = this.el.querySelector('[id$="-autocomplete"]');
    this.variables = JSON.parse(this.el.dataset.variables || '[]');
    this.selectedIndex = -1;

    // Store all option elements
    this.allOptions = Array.from(this.dropdown.querySelectorAll('.variable-option'));

    this.input.addEventListener('input', (e) => this.handleInput(e));
    this.input.addEventListener('keydown', (e) => this.handleKeydown(e));
    this.input.addEventListener('blur', () => setTimeout(() => this.hideDropdown(), 150));

    // Handle visibility toggle
    this.el.addEventListener('toggle-visibility', () => {
      const currentType = this.input.type;
      this.input.type = currentType === 'password' ? 'text' : 'password';
    });

    // Handle option clicks
    this.allOptions.forEach((option, index) => {
      const btn = option.querySelector('button');
      if (btn) {
        btn.addEventListener('mousedown', (e) => {
          e.preventDefault();
          this.insertVariable(btn.dataset.key);
        });
      }
    });
  },

  handleInput(e) {
    const value = e.target.value;
    const cursorPos = e.target.selectionStart;

    // Check if we're typing after {{
    const beforeCursor = value.substring(0, cursorPos);
    const match = beforeCursor.match(/\{\{([A-Za-z0-9_]*)$/);

    if (match) {
      this.filterAndShowDropdown(match[1]);
    } else {
      this.hideDropdown();
    }
  },

  handleKeydown(e) {
    if (!this.isDropdownVisible()) return;

    const visibleOptions = this.getVisibleOptions();

    if (e.key === 'Escape') {
      this.hideDropdown();
      e.preventDefault();
    } else if (e.key === 'ArrowDown') {
      e.preventDefault();
      this.selectedIndex = Math.min(this.selectedIndex + 1, visibleOptions.length - 1);
      this.highlightOption();
    } else if (e.key === 'ArrowUp') {
      e.preventDefault();
      this.selectedIndex = Math.max(this.selectedIndex - 1, 0);
      this.highlightOption();
    } else if (e.key === 'Enter' || e.key === 'Tab') {
      if (this.selectedIndex >= 0 && this.selectedIndex < visibleOptions.length) {
        e.preventDefault();
        const btn = visibleOptions[this.selectedIndex].querySelector('button');
        if (btn) {
          this.insertVariable(btn.dataset.key);
        }
      }
    }
  },

  filterAndShowDropdown(filter) {
    const filterLower = filter.toLowerCase();
    let hasVisible = false;

    this.allOptions.forEach(option => {
      const btn = option.querySelector('button');
      const key = btn?.dataset.key || '';
      const matches = key.toLowerCase().includes(filterLower);

      option.style.display = matches ? '' : 'none';
      if (matches) hasVisible = true;
    });

    if (hasVisible) {
      this.showDropdown();
      this.selectedIndex = 0;
      this.highlightOption();
    } else {
      this.hideDropdown();
    }
  },

  getVisibleOptions() {
    return this.allOptions.filter(opt => opt.style.display !== 'none');
  },

  highlightOption() {
    const visibleOptions = this.getVisibleOptions();
    visibleOptions.forEach((opt, idx) => {
      if (idx === this.selectedIndex) {
        opt.classList.add('bg-gray-100', 'dark:bg-gray-700');
      } else {
        opt.classList.remove('bg-gray-100', 'dark:bg-gray-700');
      }
    });
  },

  insertVariable(key) {
    const value = this.input.value;
    const cursorPos = this.input.selectionStart;

    // Find the {{ before cursor
    const beforeCursor = value.substring(0, cursorPos);
    const afterCursor = value.substring(cursorPos);
    const match = beforeCursor.match(/\{\{[A-Za-z0-9_]*$/);

    if (match) {
      const start = beforeCursor.length - match[0].length;
      const newValue = value.substring(0, start) + `{{${key}}}` + afterCursor;
      this.input.value = newValue;

      // Position cursor after the inserted variable
      const newPos = start + key.length + 4; // 4 = length of "{{" + "}}"
      this.input.setSelectionRange(newPos, newPos);

      // Trigger input event for LiveView
      this.input.dispatchEvent(new Event('input', { bubbles: true }));
    }

    this.hideDropdown();
    this.input.focus();
  },

  showDropdown() {
    this.dropdown.classList.remove('hidden');
  },

  hideDropdown() {
    this.dropdown.classList.add('hidden');
    this.selectedIndex = -1;
  },

  isDropdownVisible() {
    return !this.dropdown.classList.contains('hidden');
  }
};

export default VariableInput;
