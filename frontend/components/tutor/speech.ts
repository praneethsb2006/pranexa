const PREFERRED_VOICES = [
  /natural/i,
  /aria/i,
  /jenny/i,
  /google (uk|us) english/i,
  /samantha/i,
  /karen|serena|daniel|moira/i,
  /zira/i,
];

// Voices load asynchronously in several browsers, so the list can be empty
// right after page load. Give up waiting after this long and use the default.
const VOICE_WAIT_MS = 1200;

export function isSpeechSupported(): boolean {
  return (
    typeof window !== "undefined" &&
    "speechSynthesis" in window &&
    typeof SpeechSynthesisUtterance !== "undefined"
  );
}

// Chrome rejects speech until the visitor has interacted with the page. Returns
// false only when the browser can tell us that has not happened yet.
export function hasUserActivation(): boolean {
  if (typeof navigator === "undefined" || !navigator.userActivation) return true;
  return navigator.userActivation.hasBeenActive;
}

function pickVoice(voices: SpeechSynthesisVoice[]): SpeechSynthesisVoice | null {
  if (voices.length === 0) return null;
  const english = voices.filter((v) => /^en[-_]/i.test(v.lang));
  const pool = english.length > 0 ? english : voices;
  for (const pattern of PREFERRED_VOICES) {
    const match = pool.find((v) => pattern.test(v.name));
    if (match) return match;
  }
  return pool.find((v) => v.default) ?? pool[0];
}

// Calls `ready` once the voice list is populated (or the wait times out). It
// runs synchronously when voices are already available, so a click-initiated
// request keeps its user activation. Returns a function that stops waiting.
function whenVoicesReady(ready: () => void): () => void {
  const synth = window.speechSynthesis;
  if (synth.getVoices().length > 0) {
    ready();
    return () => {};
  }

  let timer = 0;
  const finish = () => {
    synth.removeEventListener("voiceschanged", finish);
    window.clearTimeout(timer);
    ready();
  };
  synth.addEventListener("voiceschanged", finish);
  timer = window.setTimeout(finish, VOICE_WAIT_MS);

  return () => {
    synth.removeEventListener("voiceschanged", finish);
    window.clearTimeout(timer);
  };
}

export type SpeechHandlers = {
  onStart: () => void;
  onBoundary: () => void;
  onEnd: () => void;
  onError: (reason: string) => void;
};

// Keeps a reference so the utterance is not garbage-collected mid-speech,
// which silently drops its events in some browsers.
let activeUtterance: SpeechSynthesisUtterance | null = null;

// Speaks the text and returns a function that cancels it immediately. After
// cancelling, none of the handlers are called.
export function speak(text: string, handlers: SpeechHandlers): () => void {
  const synth = window.speechSynthesis;
  let cancelled = false;
  let finished = false;
  let startTimer = 0;

  const begin = () => {
    if (cancelled) return;
    if (synth.paused) synth.resume();

    const utterance = new SpeechSynthesisUtterance(text);
    const voice = pickVoice(synth.getVoices());
    if (voice) {
      utterance.voice = voice;
      utterance.lang = voice.lang;
    } else {
      utterance.lang = "en-US";
    }
    utterance.rate = 0.95;
    utterance.pitch = 1;
    utterance.volume = 1;

    utterance.onstart = () => {
      if (!cancelled) handlers.onStart();
    };
    utterance.onboundary = () => {
      if (!cancelled) handlers.onBoundary();
    };
    utterance.onend = () => {
      if (cancelled || finished) return;
      finished = true;
      handlers.onEnd();
    };
    utterance.onerror = (event) => {
      if (cancelled || finished) return;
      finished = true;
      handlers.onError(event.error);
    };

    activeUtterance = utterance;
    synth.speak(utterance);
  };

  // Clear anything still queued so replays never overlap. Chrome can drop an
  // utterance spoken in the same tick as cancel(), so wait briefly in that case.
  const wasBusy = synth.speaking || synth.pending;
  synth.cancel();

  const stopWaiting = whenVoicesReady(() => {
    if (wasBusy) startTimer = window.setTimeout(begin, 60);
    else begin();
  });

  return () => {
    cancelled = true;
    stopWaiting();
    window.clearTimeout(startTimer);
    if (activeUtterance) {
      activeUtterance.onstart = null;
      activeUtterance.onboundary = null;
      activeUtterance.onend = null;
      activeUtterance.onerror = null;
      activeUtterance = null;
    }
    synth.cancel();
  };
}
