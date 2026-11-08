// AssistantPlace: the chip above the assistant's message box naming where
// the user was (assets/js/assistant_place.js), and the hidden field that
// sends it with the message as JSON (`assistant[place]`). The element is
// phx-update="ignore": the chip changes in this browser alone, with no
// round trip, as the user moves around an editor.
//
// The chip's × drops the place until the user goes somewhere else. The
// field is filled when the form is submitted, so it carries the place as it
// is at that moment, and emptied when the message has gone
// (`assistant:sent`). The mouse over the chip outlines the place on the
// page (assets/js/assistant_place_highlight.js).

import { currentPlace, dismissPlace, onPlace, placeLabel, placeTitle } from "../assistant_place";
import { hoverPlaceChip } from "../assistant_place_highlight";

export default {
  mounted() {
    this.chip = this.el.querySelector("[data-place-chip]");
    this.label = this.el.querySelector("[data-place-label]");
    this.input = this.el.querySelector("input[type=hidden]");
    this.form = this.el.closest("form");

    this.render = (place) => {
      this.chip.hidden = !place;
      this.label.textContent = placeLabel(place);
      this.chip.title = place ? `The assistant is told you are here: ${placeTitle(place)}` : "";
    };

    this.off = onPlace(this.render);
    this.render(currentPlace());

    this.onDismiss = (event) => {
      if (!event.target.closest("[data-place-dismiss]")) return;
      dismissPlace();
    };
    this.el.addEventListener("click", this.onDismiss);

    // The mouse over the chip shows its place on the page.
    this.onEnter = () => hoverPlaceChip(true);
    this.onLeave = () => hoverPlaceChip(false);
    this.chip.addEventListener("mouseenter", this.onEnter);
    this.chip.addEventListener("mouseleave", this.onLeave);

    // Capture: before LiveView reads the form.
    this.onSubmit = () => {
      const place = currentPlace();
      this.input.value = place ? JSON.stringify(place) : "";
    };
    if (this.form) this.form.addEventListener("submit", this.onSubmit, true);

    this.handleEvent("assistant:sent", () => {
      this.input.value = "";
    });
  },

  destroyed() {
    this.off();
    this.el.removeEventListener("click", this.onDismiss);
    this.chip.removeEventListener("mouseenter", this.onEnter);
    this.chip.removeEventListener("mouseleave", this.onLeave);
    hoverPlaceChip(false);
    if (this.form) this.form.removeEventListener("submit", this.onSubmit, true);
  },
};
