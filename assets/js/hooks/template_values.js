// A flow step editor's fields that hold a template (`${…}` or `{{…}}`)
// show, as their tooltip on hover, what the template gave on the preview
// exchange: the dry run resolves every template in the step's settings
// against the view the step started with, and the step editor puts them
// on its form as `data-template-values` (`{template: {ok: text} |
// {error: message}}`, masked for the viewer; absent without a preview).
// Executions' As recorded runs a dry run of the same exchange for these
// values alone (`data-template-source="recorded"`), and the tooltip says
// so: a template that reads an earlier step's output may have given
// something else when the exchange went through.
// A field's own title stays, after the value.

const TEMPLATE = /\$\{|\{\{/;
const FIELDS = "input[type=text], input:not([type]), textarea";

function ownTitle(field) {
  if (!("templateTitle" in field.dataset)) {
    field.dataset.templateTitle = field.getAttribute("title") || "";
  }
  return field.dataset.templateTitle;
}

function restore(field) {
  if (!("templateTitle" in field.dataset)) return;
  const own = field.dataset.templateTitle;
  if (own) field.setAttribute("title", own);
  else field.removeAttribute("title");
  delete field.dataset.templateTitle;
}

const RECORDED_NOTE = "(from a dry run of this exchange, not the recording)";

function valueText(entry, recorded) {
  if (!entry) {
    return recorded
      ? "No value: the dry run of this exchange did not reach this step"
      : "No value on the preview exchange yet: the preview runs again after a change";
  }
  if ("ok" in entry) {
    const value = entry.ok === "" ? "= (empty)" : `= ${entry.ok}`;
    return recorded ? `${value}\n${RECORDED_NOTE}` : value;
  }
  return recorded
    ? `Does not resolve on a dry run of this exchange: ${entry.error}`
    : `Does not resolve on the preview exchange: ${entry.error}`;
}

export default {
  mounted() {
    this.onOver = (event) => {
      const field = event.target.closest?.(FIELDS);
      if (!field || !this.el.contains(field)) return;

      const json = this.el.dataset.templateValues;
      if (!json || !TEMPLATE.test(field.value)) {
        restore(field);
        return;
      }

      let values;
      try {
        values = JSON.parse(json);
      } catch (error) {
        console.error("TemplateValues: unreadable data-template-values", error);
        return;
      }

      const own = ownTitle(field);
      const recorded = this.el.dataset.templateSource === "recorded";
      const text = valueText(values[field.value], recorded);
      field.setAttribute("title", own ? `${text}\n\n${own}` : text);
    };

    this.el.addEventListener("mouseover", this.onOver, { passive: true });
  },

  destroyed() {
    this.el.removeEventListener("mouseover", this.onOver);
  },
};
