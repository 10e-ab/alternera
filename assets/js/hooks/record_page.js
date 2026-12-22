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

// The pictures of systems and people are linked by address in the page;
// a saved file carries them as data URIs instead, so it looks the same
// anywhere, and a PNG (drawn from the SVG as an image) shows them at all.
const embedImages = async (copy) => {
  const images = Array.from(copy.querySelectorAll("image"));
  const cache = new Map();
  await Promise.all(
    images.map(async (image) => {
      const href = image.getAttribute("href") || image.getAttribute("xlink:href");
      if (!href || href.startsWith("data:")) return;
      if (!cache.has(href)) {
        cache.set(
          href,
          fetch(href, { credentials: "same-origin" })
            .then((response) => (response.ok ? response.blob() : null))
            .then(
              (blob) =>
                blob &&
                new Promise((resolve) => {
                  const reader = new FileReader();
                  reader.onload = () => resolve(reader.result);
                  reader.onerror = () => resolve(null);
                  reader.readAsDataURL(blob);
                }),
            )
            .catch(() => null),
        );
      }
      const data = await cache.get(href);
      if (data) image.setAttribute("href", data);
      else image.remove();
    }),
  );
};

// A copy of the svg with each element's computed look written on it, so the
// file looks the same outside the page (no stylesheet, no custom properties).
const standalone = async (svg) => {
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
  await embedImages(copy);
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
    this.el.addEventListener("click", async (event) => {
      const button = event.target.closest("[data-export]");
      if (!button) return;
      const svg = this.el.querySelector("svg[data-picture]");
      if (!svg) return;
      const name = this.el.dataset.name || "picture";
      const text = await standalone(svg);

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

// PictureSetting: the drop zone of a picture's setting (components/
// picture_setting.ex). A dropped or chosen file is checked for type and
// size; a PNG or JPEG is cropped to its middle square and scaled to at
// most 256 px, an SVG is sent as it is (the server cleans it). The result
// goes to the component as base64 ("image"); a refusal as "image_refused".
// A picture the assistant prepared names an image the user attached to the
// conversation in data-proposed-src: it is fetched (same origin, the
// user's own session) and cropped the same way, so the server never
// decodes it. Such an image may also be a GIF or WebP, which becomes a
// PNG, and the file limit does not apply: the cropped result is checked.
const PICTURE_SIDE = 256;
const PROPOSED_TYPES = ["image/png", "image/jpeg", "image/gif", "image/webp"];

export const PictureSetting = {
  mounted() {
    const input = this.el.querySelector("input[type=file]");
    if (input) input.addEventListener("change", () => input.files[0] && this.take(input.files[0]));
    this.el.addEventListener("dragover", (event) => {
      event.preventDefault();
      this.el.setAttribute("data-over", "");
    });
    this.el.addEventListener("dragleave", () => this.el.removeAttribute("data-over"));
    this.el.addEventListener("drop", (event) => {
      event.preventDefault();
      this.el.removeAttribute("data-over");
      const file = event.dataTransfer && event.dataTransfer.files[0];
      if (file) this.take(file);
    });
    this.takeProposed();
  },
  updated() {
    this.takeProposed();
  },
  takeProposed() {
    const src = this.el.dataset.proposedSrc;
    if (!src || src === this.proposedSrc) return;
    this.proposedSrc = src;
    // The dialog was closed, another kind picked or a file chosen meanwhile.
    const stale = () => !this.el.isConnected || this.el.dataset.proposedSrc !== src;
    fetch(src, { credentials: "same-origin" })
      .then((response) => {
        if (!response.ok) throw new Error(`status ${response.status}`);
        return response.blob();
      })
      .then((blob) => {
        if (stale()) return;
        if (!PROPOSED_TYPES.includes(blob.type)) {
          return this.refuse("The attached file is not a PNG, JPG, GIF or WebP image.");
        }
        this.crop(blob, blob.type === "image/jpeg" ? "image/jpeg" : "image/png");
      })
      .catch((error) => {
        console.error("PictureSetting: the attached image could not be fetched", error);
        if (stale()) return;
        this.refuse("The attached image could not be read. Attach it again, or choose a file.");
      });
  },
  refuse(reason) {
    this.pushEventTo(this.el, "image_refused", { reason });
  },
  take(file) {
    const system = this.el.dataset.owner === "system";
    const limit = Number(this.el.dataset.limit);
    const types = system ? ["image/png", "image/jpeg", "image/svg+xml"] : ["image/png", "image/jpeg"];
    if (!types.includes(file.type)) {
      return this.refuse(system ? "Choose a PNG, JPG or SVG file." : "Choose a PNG or JPG file.");
    }
    if (file.size > limit) {
      return this.refuse(`The file is larger than ${limit >= 1048576 ? limit / 1048576 + " MB" : limit / 1024 + " KB"}.`);
    }
    const reader = new FileReader();
    if (file.type === "image/svg+xml") {
      reader.onload = () => this.send(reader.result.split(",")[1]);
      reader.readAsDataURL(file);
      return;
    }
    this.crop(file, file.type === "image/png" ? "image/png" : "image/jpeg");
  },
  // Crops `blob` to its middle square, at most PICTURE_SIDE wide, as `type`.
  crop(blob, type) {
    const reader = new FileReader();
    reader.onload = () => {
      const image = new Image();
      image.onload = () => {
        const side = Math.min(image.naturalWidth, image.naturalHeight);
        const out = Math.min(side, PICTURE_SIDE);
        const canvas = document.createElement("canvas");
        canvas.width = out;
        canvas.height = out;
        const context = canvas.getContext("2d");
        context.imageSmoothingQuality = "high";
        context.drawImage(
          image,
          (image.naturalWidth - side) / 2,
          (image.naturalHeight - side) / 2,
          side,
          side,
          0,
          0,
          out,
          out,
        );
        this.send(canvas.toDataURL(type, 0.9).split(",")[1]);
      };
      image.onerror = () => this.refuse("The file could not be read as an image.");
      image.src = reader.result;
    };
    reader.readAsDataURL(blob);
  },
  send(data) {
    this.pushEventTo(this.el, "image", { data });
  },
};
