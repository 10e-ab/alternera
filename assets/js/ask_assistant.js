// A page's Ask the assistant (`AlterneraWeb.Components.AskAssistant`):
// its button dispatches `alternera:ask-assistant` with `{text}`, a
// question about what the user is looking at, and this puts it in the
// assistant's message box for the user to read, change and send. Nothing
// is sent from here.
//
// With the sidebar open the text goes into the box (#assistant-input) at
// once; closed, it goes into the box's draft (sessionStorage, as the
// AssistantInput hook keeps it) and the navbar's toggle opens the sidebar,
// whose box puts the draft back when it mounts. Either way it comes after
// what the box already holds, so nothing typed is lost, and the box gets
// the focus. The click itself sets the assistant's place (assistant_place.js
// reads it on pointerdown), so the message carries where it was asked.

import { readDraft, writeDraft } from "./hooks/assistant_input.js";

const INPUT = "#assistant-input";
const TOGGLE = "#assistant-toggle";
const NEW_CONVERSATION = "#assistant-new-conversation";
const WAIT_MS = 5000;

// The box's text with `text` after it, a blank line between.
export function mergeDraft(existing, text) {
  const before = (existing || "").replace(/\s+$/, "");
  return before === "" ? text : `${before}\n\n${text}`;
}

function fill(input, text) {
  // Asked twice (a page reloaded before the first was sent), it is there once.
  if (!input.value.includes(text)) input.value = mergeDraft(input.value, text);
  // The hook keeps the draft and fits the box on input.
  input.dispatchEvent(new Event("input", { bubbles: true }));
  input.focus();
  input.setSelectionRange(input.value.length, input.value.length);
}

// The box once the sidebar has drawn it, or null after WAIT_MS.
function whenInput(callback) {
  const found = document.querySelector(INPUT);
  if (found) return callback(found);

  const observer = new MutationObserver(() => {
    const input = document.querySelector(INPUT);
    if (input) {
      observer.disconnect();
      clearTimeout(timer);
      callback(input);
    }
  });
  const timer = setTimeout(() => {
    observer.disconnect();
    console.warn("Ask the assistant: the assistant's message box did not appear");
  }, WAIT_MS);
  observer.observe(document.body, { childList: true, subtree: true });
}

export function initAskAssistant() {
  // The server asks the same way (`push_event(socket, "alternera:ask-assistant-now", %{text})`),
  // for a page that opens with a question ready: a request started with
  // Draft the request. Without an assistant on the page nothing happens.
  // `fresh: true` starts a new conversation for it first, so the question
  // is not added to whatever conversation the sidebar last showed.
  window.addEventListener("phx:alternera:ask-assistant-now", (event) => {
    const { text, fresh } = event.detail || {};
    if (typeof text !== "string" || text.trim() === "") return;
    if (!document.querySelector(TOGGLE) && !document.querySelector(INPUT)) return;
    if (!fresh) {
      window.dispatchEvent(new CustomEvent("alternera:ask-assistant", { detail: { text } }));
      return;
    }
    if (!document.querySelector(INPUT)) document.querySelector(TOGGLE).click();
    whenInput(() => {
      const button = document.querySelector(NEW_CONVERSATION);
      if (button) button.click();
      // The new conversation redraws the sidebar; fill the box after it.
      setTimeout(() => whenInput((box) => fill(box, text)), 400);
    });
  });

  window.addEventListener("alternera:ask-assistant", (event) => {
    const text = event.detail && event.detail.text;
    if (typeof text !== "string" || text.trim() === "") return;

    const input = document.querySelector(INPUT);
    if (input) return fill(input, text);

    const toggle = document.querySelector(TOGGLE);
    if (!toggle) {
      console.warn("Ask the assistant: no assistant on this page");
      return;
    }
    writeDraft(mergeDraft(readDraft(), text));
    toggle.click();
    whenInput((box) => {
      box.focus();
      box.setSelectionRange(box.value.length, box.value.length);
    });
  });
}
