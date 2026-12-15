// Record pages (systems, people, requests, alerts): text edited in place
// and the generated picture's export.
//
// InlineEdit: on a contenteditable element (phx-update="ignore", so a
// re-render never takes the text from under the cursor). On blur, when the
// text changed, it pushes `data-event` (default "inline_save") with
// {field: data-field, value: text, ...data-value-*}. Enter ends a one-line
// field (data-multiline absent); Escape puts the text back. Pasted content
// goes in as plain text. The server answers with push_event("record-saved")
// and the page's `.alternera-saved` mark (data-saved-for or the nearest)
// shows "Saved" for a moment; a refusal comes back as "record-refused" with
// the field and the old value, which is put back.
//
// PictureExport: on the picture card. Buttons inside with data-export="svg"
// or "png" download the card's first <svg>, its colours inlined from the
// page's computed styles, as a file named data-name.

const readText = (el) => {
  // innerText keeps the paragraphs a person sees; collapse what browsers add.
  return el.innerText.replace(/ /g, " ").replace(/\n{3,}/g, "\n\n").trim();
};

export const InlineEdit = {
  mounted() {
    // The text arrives with no whitespace around it (phx-no-format on the
    // element); a one-line field that has some is trimmed, so that a blank
    // field is :empty and shows its placeholder.
    if (!this.el.children.length && this.el.textContent !== this.el.textContent.trim()) {
      this.el.textContent = this.el.textContent.trim();
    }
    this.original = readText(this.el);
    this.multiline = this.el.hasAttribute("data-multiline");
    this.el.setAttribute("contenteditable", this.multiline ? "true" : "plaintext-only");
    this.el.setAttribute("spellcheck", "false");

    // An empty section shows a dashed box (data-starts=<this id>) instead;
    // a click on it swaps it for this element and starts the writing.
    this.starter = () => document.querySelector(`[data-starts="${this.el.id}"]`);
    const starter = this.starter();
    if (starter) {
      starter.addEventListener("click", () => {
        starter.style.display = "none";
        this.el.classList.remove("hidden");
        this.el.focus();
      });
    }

    this.el.addEventListener("paste", (event) => {
      event.preventDefault();
      const text = (event.clipboardData || window.clipboardData).getData("text/plain");
      document.execCommand("insertText", false, this.multiline ? text : text.replace(/\s*\n\s*/g, " "));
    });

    this.el.addEventListener("keydown", (event) => {
      if (event.key === "Escape") {
        this.el.innerText = this.original;
        this.el.blur();
      } else if (event.key === "Enter" && !this.multiline) {
        event.preventDefault();
        this.el.blur();
      }
    });

    this.el.addEventListener("blur", () => {
      const value = readText(this.el);
      const box = this.starter();
      if (value === "" && box) {
        this.el.classList.add("hidden");
        box.style.display = "";
      }
      if (value === this.original) return;
      const payload = { field: this.el.dataset.field, value };
      for (const [key, val] of Object.entries(this.el.dataset)) {
        if (key.startsWith("value") && key.length > 5) {
          payload[key.charAt(5).toLowerCase() + key.slice(6)] = val;
        }
      }
      this.original = value;
      this.pushEvent(this.el.dataset.event || "inline_save", payload);
    });

    this.handleEvent("record-refused", ({ field, value, id }) => {
      if (field !== this.el.dataset.field) return;
      if (id && this.el.dataset.valueId && this.el.dataset.valueId !== String(id)) return;
      this.el.innerText = value || "";
      this.original = readText(this.el);
    });
  },
};

export const SavedMark = {
  mounted() {
    this.handleEvent("record-saved", () => {
      this.el.setAttribute("data-on", "");
      clearTimeout(this.timer);
      this.timer = setTimeout(() => this.el.removeAttribute("data-on"), 1600);
    });
  },
  destroyed() {
    clearTimeout(this.timer);
  },
};

const STYLE_PROPS = [
  "fill",
  "stroke",
  "stroke-width",
  "stroke-dasharray",
  "opacity",
  "font-size",
  "font-weight",
  "font-family",
  "letter-spacing",
];

// A copy of the svg with each element's computed look written on it, so the
// file looks the same outside the page (no stylesheet, no custom properties).
const standalone = (svg) => {
  const copy = svg.cloneNode(true);
  const source = svg.querySelectorAll("*");
  const target = copy.querySelectorAll("*");
  source.forEach((node, index) => {
    const style = getComputedStyle(node);
    const out = target[index];
    STYLE_PROPS.forEach((prop) => {
      const value = style.getPropertyValue(prop);
      if (value) out.style.setProperty(prop, value);
    });
    out.style.removeProperty("animation");
  });
  copy.setAttribute("xmlns", "http://www.w3.org/2000/svg");
  const box = svg.viewBox.baseVal;
  copy.setAttribute("width", box.width);
  copy.setAttribute("height", box.height);
  const background = getComputedStyle(document.documentElement).getPropertyValue("--alternera-page-card").trim();
  const rect = document.createElementNS("http://www.w3.org/2000/svg", "rect");
  rect.setAttribute("x", box.x);
  rect.setAttribute("y", box.y);
  rect.setAttribute("width", box.width);
  rect.setAttribute("height", box.height);
  rect.setAttribute("fill", background || "#ffffff");
  copy.insertBefore(rect, copy.firstChild);
  return new XMLSerializer().serializeToString(copy);
};

const download = (href, name) => {
  const link = document.createElement("a");
  link.href = href;
  link.download = name;
  document.body.appendChild(link);
  link.click();
  link.remove();
};

export const PictureExport = {
  mounted() {
    this.el.addEventListener("click", (event) => {
      const button = event.target.closest("[data-export]");
      if (!button) return;
      const svg = this.el.querySelector("svg[data-picture]");
      if (!svg) return;
      const name = this.el.dataset.name || "picture";
      const text = standalone(svg);

      if (button.dataset.export === "svg") {
        const url = URL.createObjectURL(new Blob([text], { type: "image/svg+xml" }));
        download(url, `${name}.svg`);
        setTimeout(() => URL.revokeObjectURL(url), 1000);
      } else if (button.dataset.export === "png") {
        const box = svg.viewBox.baseVal;
        const scale = 2;
        const image = new Image();
        image.onload = () => {
          const canvas = document.createElement("canvas");
          canvas.width = box.width * scale;
          canvas.height = box.height * scale;
          const context = canvas.getContext("2d");
          context.scale(scale, scale);
          context.drawImage(image, 0, 0);
          download(canvas.toDataURL("image/png"), `${name}.png`);
        };
        image.src = "data:image/svg+xml;charset=utf-8," + encodeURIComponent(text);
      }
    });
  },
};
