// What the assistant's message box attaches (AssistantInput hook): files
// pasted from the clipboard, dropped on the box or picked with its attach
// button. The server decides what a file is from its bytes
// (`Assistant.Attachments`); this side only picks the files out of a paste,
// names a pasted screenshot and scales a large picture down.

// A picture past this many pixels on its long side is scaled down to it:
// the models read no finer detail, and it keeps an upload, and the
// tokens a picture costs, small.
export const MAX_EDGE = 1568;

// The server refuses a larger image (`Attachments.max_bytes(:image)`).
export const MAX_IMAGE_BYTES = 5 * 1024 * 1024;

// The formats a canvas can write back; a GIF is left as it is (it may move).
const SCALABLE = ["image/png", "image/jpeg", "image/webp"];

const isImage = (file) => typeof file.type === "string" && file.type.startsWith("image/");

// The files a paste carries, or none when it is text to paste as text.
//
// A paste that carries files and text is text when every file is a picture
// and the text is more than the files' names: a spreadsheet's or a word
// processor's copy puts a picture of the selection beside its text, and the
// text is what was meant. A screenshot carries no text; a file copied in a
// file manager carries at most its name.
export const pastedFiles = (clipboardData) => {
  if (!clipboardData) return [];

  let files = Array.from(clipboardData.files || []);
  if (files.length === 0 && clipboardData.items) {
    files = Array.from(clipboardData.items)
      .filter((item) => item.kind === "file")
      .map((item) => item.getAsFile())
      .filter(Boolean);
  }
  if (files.length === 0) return [];

  const text = (clipboardData.getData && clipboardData.getData("text/plain")) || "";
  const names = new Set(files.map((file) => file.name));
  const onlyNames = text
    .split(/\r?\n/)
    .map((line) => line.trim())
    .filter((line) => line !== "")
    .every((line) => names.has(line.split("/").pop()));

  if (text.trim() !== "" && !onlyNames && files.every(isImage)) return [];
  return files;
};

// A pasted screenshot comes as "image.png" (or with no name): it is named
// by the time it was pasted, so two in one message tell apart.
export const pastedName = (file, now = new Date()) => {
  const name = file.name || "";
  if (name !== "" && !/^image\.(png|jpe?g|gif|webp)$/i.test(name)) return name;

  const ext = (file.type || "image/png").split("/")[1].replace("jpeg", "jpg");
  const pad = (n) => String(n).padStart(2, "0");
  const time = `${pad(now.getHours())}${pad(now.getMinutes())}${pad(now.getSeconds())}`;
  return `pasted-${time}.${ext}`;
};

// The size a picture is drawn at: its own, or scaled to MAX_EDGE on its
// long side.
export const fittedSize = (width, height, maxEdge = MAX_EDGE) => {
  const ratio = Math.min(1, maxEdge / Math.max(width, height));
  return { width: Math.round(width * ratio), height: Math.round(height * ratio) };
};

const extFor = (type) => ({ "image/png": "png", "image/jpeg": "jpg", "image/webp": "webp" })[type];

const renamed = (name, type) => {
  const ext = extFor(type);
  const base = name.replace(/\.[^.]+$/, "");
  return `${base || "image"}.${ext}`;
};

const toBlob = (canvas, type, quality) =>
  new Promise((resolve) => canvas.toBlob(resolve, type, quality));

// The picture, scaled down when it is larger than MAX_EDGE or than the
// server takes; a PNG that is still too large becomes a JPEG. Anything
// that is not a picture, or that the browser cannot decode, goes as it is
// and the server decides.
export const scaled = async (file) => {
  if (!SCALABLE.includes(file.type) || typeof createImageBitmap !== "function") return file;

  try {
    const bitmap = await createImageBitmap(file);
    const { width, height } = fittedSize(bitmap.width, bitmap.height);
    if (width === bitmap.width && file.size <= MAX_IMAGE_BYTES) {
      bitmap.close && bitmap.close();
      return file;
    }

    const canvas = document.createElement("canvas");
    canvas.width = width;
    canvas.height = height;
    canvas.getContext("2d").drawImage(bitmap, 0, 0, width, height);
    bitmap.close && bitmap.close();

    let type = file.type;
    let blob = await toBlob(canvas, type, 0.9);
    if (!blob || blob.size > MAX_IMAGE_BYTES) {
      type = "image/jpeg";
      blob = await toBlob(canvas, type, 0.85);
    }
    if (!blob) return file;

    return new File([blob], renamed(file.name, type), { type });
  } catch (_error) {
    return file;
  }
};
