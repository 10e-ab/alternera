// Client-side timers that count up from a server-rendered start time, once a
// second, as "~42s", "~3m 7s" or "~2h 5m".
//
// makeElapsedTimer(datasetKey, {restartOnUpdate}) reads the ISO start time
// from this.el.dataset[datasetKey]; a start time that does not parse leaves
// the element's text alone. With restartOnUpdate the timer starts over from
// the (possibly new) start time after every LiveView patch of the element.

export function formatElapsed(seconds) {
  if (seconds < 60) return `~${seconds}s`;
  if (seconds < 3600) {
    const m = Math.floor(seconds / 60);
    const s = seconds % 60;
    return `~${m}m ${s}s`;
  }
  const h = Math.floor(seconds / 3600);
  const m = Math.floor((seconds % 3600) / 60);
  return `~${h}h ${m}m`;
}

export function makeElapsedTimer(datasetKey, { restartOnUpdate = false } = {}) {
  const hook = {
    mounted() {
      this.startTimer();
    },
    destroyed() {
      this.stopTimer();
    },
    startTimer() {
      this.stopTimer();
      const startedAt = new Date(this.el.dataset[datasetKey]).getTime();
      if (isNaN(startedAt)) return;
      const tick = () => {
        const elapsed = Math.floor((Date.now() - startedAt) / 1000);
        this.el.textContent = formatElapsed(elapsed);
      };
      tick();
      this.timer = setInterval(tick, 1000);
    },
    stopTimer() {
      if (this.timer) {
        clearInterval(this.timer);
        this.timer = null;
      }
    },
  };

  if (restartOnUpdate) {
    hook.updated = function () {
      this.startTimer();
    };
  }

  return hook;
}

// Active connections (Live monitor), counting up from connected_at.
export const ConnectionTimer = makeElapsedTimer("connectedAt");

// Pending HTTP exchanges, counting up from requested_at. When the response
// arrives the element is re-rendered without the hook and LiveView destroys
// it; until then a patch restarts the timer.
export const PendingTimer = makeElapsedTimer("requestedAt", { restartOnUpdate: true });
