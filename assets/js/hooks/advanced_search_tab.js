const AdvancedSearchTab = {
  mounted() {
    this.handleEvent("focus_last_condition", () => {
      requestAnimationFrame(() => {
        const rows = document.querySelectorAll(".condition-row");
        if (rows.length > 0) {
          const select = rows[rows.length - 1].querySelector("select[name='field']");
          if (select) select.focus();
        }
      });
    });
  },
};

export default AdvancedSearchTab;
