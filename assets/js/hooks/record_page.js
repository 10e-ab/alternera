// Record pages (systems, people, requests, alerts): text edited in place
// and the generated picture's export.
//
// InlineEdit: a one-line text (a title, the sentence under it, a rail
// value) on a contenteditable element (phx-update="ignore", so a re-render
// never takes the text from under the cursor). On blur, when the text
// changed, it pushes `data-event` (default "inline_save") with {field:
// data-field, value: text, ...data-value-*}. Enter ends it; Escape puts
// the text back. Pasted content goes in as plain text on one line. The
// server answers with push_event("record-saved") and the page's
// `.alternera-saved` mark (data-saved-for or the nearest) shows "Saved"
// for a moment; a refusal comes back as "record-refused" with the field
// and the old value, which is put back. A long text, in Markdown, is
// ProseEdit's (prose_edit.js).
//
// PictureExport: on the picture card. Buttons inside with data-export="svg"
// or "png" download the card's first <svg>, its colours inlined from the
// page's computed styles, as a file named data-name. It also zooms the
// picture as the pipeline flow's canvas does: buttons with data-zoom="in" /
// "out" / "actual" (100%) / "fit", Ctrl/Cmd + wheel or a trackpad pinch
// towards the pointer, + - 0 f while the picture ([data-picture-viewport])
// has focus, and a drag moves a zoomed picture (a drag is not a click: the
// click after it does not pick a system). The scale is screen pixels per
// viewBox unit, 100% the picture's own size, from ZOOM_MIN to ZOOM_MAX; a
// picture starts fitted (`scale` null: the whole of it in the card, its
// percentage whatever that comes to). The zoom is the browser's alone and
// outlives a re-render, which drops the attributes it sets.
// data-zoom="fullscreen" shows the card alone, as the pipeline flow's
// Fullscreen does (the Fullscreen API on the card, Esc leaves); entering
// or leaving fits the picture again.

import { inlinePayload } from "./prose_edit_state";

const readText = (el) => el.innerText.replace(/\u00a0/g, " ").replace(/\s*\n\s*/g, " ").trim();

export const InlineEdit = {
  mounted() {
    // The text arrives with no whitespace around it (phx-no-format on the
    // element); one that has some is trimmed, so that a blank field is
    // :empty and shows its placeholder.
    if (!this.el.children.length && this.el.textContent !== this.el.textContent.trim()) {
      this.el.textContent = this.el.textContent.trim();
    }
    this.original = readText(this.el);
    this.el.setAttribute("contenteditable", "plaintext-only");
    this.el.setAttribute("spellcheck", "false");

    this.el.addEventListener("paste", (event) => {
      event.preventDefault();
      const text = (event.clipboardData || window.clipboardData).getData("text/plain");
      document.execCommand("insertText", false, text.replace(/\s*\n\s*/g, " "));
    });

    this.el.addEventListener("keydown", (event) => {
      if (event.key === "Escape") {
        this.el.innerText = this.original;
        this.el.blur();
      } else if (event.key === "Enter") {
        event.preventDefault();
        this.el.blur();
      }
    });

    this.el.addEventListener("blur", () => {
      const value = readText(this.el);
      if (value === this.original) return;
      this.original = value;
      this.pushEvent(this.el.dataset.event || "inline_save", inlinePayload(this.el.dataset, value));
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

const ZOOM_MIN = 0.2;
const ZOOM_MAX = 2.5;
const ZOOM_STEP = 1.25;
const DRAG_THRESHOLD = 4;

export const PictureExport = {
  mounted() {
    this.scale = null;
    this.setUpZoom();
    this.applyZoom();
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
  beforeUpdate() {
    const viewport = this.viewport();
    if (viewport) this.scrolled = [viewport.scrollLeft, viewport.scrollTop];
  },
  updated() {
    this.applyZoom();
    const viewport = this.viewport();
    if (viewport && this.scrolled) [viewport.scrollLeft, viewport.scrollTop] = this.scrolled;
  },
  destroyed() {
    document.removeEventListener("fullscreenchange", this.onFullscreen);
  },
  viewport() {
    return this.el.querySelector("[data-picture-viewport]");
  },
  toggleFullscreen() {
    if (document.fullscreenElement === this.el) {
      document.exitFullscreen().catch((err) => console.warn("PictureExport: exit fullscreen", err));
    } else if (this.el.requestFullscreen) {
      this.el.requestFullscreen().catch((err) => console.warn("PictureExport: fullscreen refused", err));
    }
  },
  setUpZoom() {
    this.el.addEventListener("click", (event) => {
      const button = event.target.closest("[data-zoom]");
      if (!button) return;
      const kind = button.dataset.zoom;
      if (kind === "fullscreen") return this.toggleFullscreen();
      if (kind === "fit") this.fit();
      else if (kind === "actual") this.zoomTo(1);
      else this.zoomTo(kind === "in" ? this.current() * ZOOM_STEP : this.current() / ZOOM_STEP);
    });

    this.onFullscreen = () => {
      const label = this.el.querySelector("[data-picture-fullscreen-label]");
      if (label) label.textContent = document.fullscreenElement === this.el ? "Exit fullscreen" : "Fullscreen";
      this.fit();
    };
    document.addEventListener("fullscreenchange", this.onFullscreen);

    const viewport = this.viewport();
    if (!viewport) return;

    // Ctrl/Cmd + wheel, and a pinch (which arrives as a ctrl wheel); a
    // plain wheel scrolls as ever.
    viewport.addEventListener(
      "wheel",
      (event) => {
        if (!(event.ctrlKey || event.metaKey)) return;
        event.preventDefault();
        this.zoomTo(this.current() * Math.exp(-event.deltaY * 0.002), event);
      },
      { passive: false },
    );

    viewport.addEventListener("keydown", (event) => {
      if (event.target !== viewport || event.ctrlKey || event.metaKey || event.altKey) return;
      if (event.key === "f") {
        event.preventDefault();
        return this.fit();
      }
      const next = { "+": this.current() * ZOOM_STEP, "=": this.current() * ZOOM_STEP, "-": this.current() / ZOOM_STEP, 0: 1 }[event.key];
      if (next === undefined) return;
      event.preventDefault();
      this.zoomTo(next);
    });

    // A drag moves a zoomed picture. Past the threshold it is a drag, and
    // the click it ends in is swallowed before LiveView sees it.
    let drag = null;
    viewport.addEventListener("pointerdown", (event) => {
      if (this.scale === null || event.button !== 0) return;
      drag = { x: event.clientX, y: event.clientY, left: viewport.scrollLeft, top: viewport.scrollTop, id: event.pointerId, moved: false };
    });
    viewport.addEventListener("pointermove", (event) => {
      if (!drag || event.pointerId !== drag.id) return;
      const dx = event.clientX - drag.x;
      const dy = event.clientY - drag.y;
      if (!drag.moved && Math.hypot(dx, dy) < DRAG_THRESHOLD) return;
      if (!drag.moved) {
        drag.moved = true;
        viewport.setPointerCapture(event.pointerId);
        viewport.setAttribute("data-panning", "");
      }
      viewport.scrollLeft = drag.left - dx;
      viewport.scrollTop = drag.top - dy;
    });
    const end = (event) => {
      if (!drag || event.pointerId !== drag.id) return;
      if (drag.moved) {
        viewport.removeAttribute("data-panning");
        const swallow = (click) => {
          click.preventDefault();
          click.stopPropagation();
        };
        viewport.addEventListener("click", swallow, { capture: true, once: true });
        setTimeout(() => viewport.removeEventListener("click", swallow, { capture: true }), 0);
      }
      drag = null;
    };
    viewport.addEventListener("pointerup", end);
    viewport.addEventListener("pointercancel", end);
  },
  svg() {
    const viewport = this.viewport();
    return viewport && viewport.querySelector("svg[data-picture]");
  },
  // The scale of the fitted picture: the width the drawing takes in its
  // box (the viewBox keeps its shape, so a tall picture in a wide box is
  // drawn narrower than the box) per viewBox unit. Measured while fitted.
  fitScale() {
    const svg = this.svg();
    const view = svg && svg.viewBox.baseVal;
    if (!view || !view.width || !view.height) return 1;
    const rect = svg.getBoundingClientRect();
    return Math.min(rect.width / view.width, rect.height / view.height);
  },
  current() {
    return this.scale === null ? this.fitScale() : this.scale;
  },
  fit() {
    this.scale = null;
    this.applyZoom();
  },
  // To `scale`, the point under the pointer (`at`, a mouse event), or else
  // the middle of what is seen, kept where it is.
  zoomTo(scale, at) {
    const viewport = this.viewport();
    const svg = this.svg();
    if (!svg) return;
    const next = Math.min(ZOOM_MAX, Math.max(ZOOM_MIN, scale));
    if (Math.abs(next - this.current()) < 0.001) return;

    // Zoomed, the card keeps the height it had fitted.
    if (this.scale === null) this.fitHeight = viewport.clientHeight;

    const box = viewport.getBoundingClientRect();
    const sx = at ? at.clientX : box.left + viewport.clientWidth / 2;
    const sy = at ? at.clientY : box.top + viewport.clientHeight / 2;
    const point = new DOMPoint(sx, sy).matrixTransform(svg.getScreenCTM().inverse());

    this.scale = next;
    this.applyZoom();

    const moved = point.matrixTransform(svg.getScreenCTM());
    viewport.scrollLeft += moved.x - sx;
    viewport.scrollTop += moved.y - sy;
  },
  applyZoom() {
    const viewport = this.viewport();
    const svg = this.svg();
    if (!viewport || !svg) return;
    if (this.scale === null) {
      viewport.removeAttribute("data-zoomed");
      viewport.style.removeProperty("--alternera-picture-width");
      viewport.style.removeProperty("height");
    } else {
      viewport.setAttribute("data-zoomed", "");
      viewport.style.setProperty("--alternera-picture-width", `${svg.viewBox.baseVal.width * this.scale}px`);
      viewport.style.height = `${this.fitHeight}px`;
    }
    const label = this.el.querySelector("[data-picture-zoom-label]");
    if (label) label.textContent = `${Math.round(this.current() * 100)}%`;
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
