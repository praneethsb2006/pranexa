"use client";

import { useCallback, useEffect, useRef, useState } from "react";
import { hasUserActivation, isSpeechSupported, speak } from "./speech";
import {
  type AudioState,
  SILENT_SPEECH_MS,
  STAGE_MS,
  type Stage,
  type TutorAnim,
  WELCOME_TEXT,
} from "./types";

const nowSeconds = () => performance.now() / 1000;

// Long enough for the voice list to load (up to 1.2s) plus the start event.
const START_TIMEOUT_MS = 3200;

// Runs the five welcome stages in order and owns every timer and the speech
// request, so unmounting or replaying always cancels the previous run.
export function useWelcomeSequence(autoplay: boolean) {
  const anim = useRef<TutorAnim>({
    stage: "invite",
    stageStart: 0,
    speaking: false,
    lastBoundary: -10,
    staticPose: true,
  });
  const [stage, setStage] = useState<Stage>("appear");
  const [started, setStarted] = useState(false);
  const [done, setDone] = useState(false);
  const [audio, setAudio] = useState<AudioState>("pending");
  const [audioError, setAudioError] = useState<string | null>(null);
  const [soundOn, setSoundOn] = useState(true);

  const soundOnRef = useRef(true);
  const runId = useRef(0);
  const timers = useRef<number[]>([]);
  const cancelSpeech = useRef<(() => void) | null>(null);

  const enter = useCallback((next: Stage) => {
    anim.current.stage = next;
    anim.current.stageStart = nowSeconds();
    anim.current.staticPose = false;
    setStage(next);
  }, []);

  const clearAll = useCallback(() => {
    runId.current += 1;
    timers.current.forEach((id) => window.clearTimeout(id));
    timers.current = [];
    cancelSpeech.current?.();
    cancelSpeech.current = null;
    anim.current.speaking = false;
  }, []);

  const schedule = useCallback((id: number, ms: number, fn: () => void) => {
    timers.current.push(
      window.setTimeout(() => {
        if (runId.current === id) fn();
      }, ms),
    );
  }, []);

  const finishSpeaking = useCallback(
    (id: number) => {
      if (runId.current !== id) return;
      cancelSpeech.current = null;
      anim.current.speaking = false;
      setAudio((current) => (current === "playing" ? "done" : current));
      schedule(id, 500, () => {
        enter("invite");
        setDone(true);
      });
    },
    [enter, schedule],
  );

  // The mouth still moves for the estimated duration when no sound plays, so
  // the captions and the character stay together.
  const speakSilently = useCallback(
    (id: number) => {
      anim.current.speaking = true;
      schedule(id, SILENT_SPEECH_MS, () => finishSpeaking(id));
    },
    [finishSpeaking, schedule],
  );

  const beginSpeaking = useCallback(
    (id: number, viaGesture: boolean) => {
      enter("speak");
      setAudioError(null);

      if (!soundOnRef.current) {
        setAudio("muted");
        speakSilently(id);
        return;
      }
      if (!isSpeechSupported()) {
        setAudio("unsupported");
        speakSilently(id);
        return;
      }
      // Without a click the browser would reject the request, so say so
      // straight away instead of pretending speech is starting.
      if (!viaGesture && !hasUserActivation()) {
        setAudio("blocked");
        speakSilently(id);
        return;
      }

      setAudio("starting");
      let settled = false;
      const fail = (state: "blocked" | "error", reason: string) => {
        if (settled || runId.current !== id) return;
        settled = true;
        console.warn(`Pranexa welcome speech did not play: ${reason}`);
        cancelSpeech.current?.();
        cancelSpeech.current = null;
        setAudioError(reason);
        setAudio(state);
        speakSilently(id);
      };

      cancelSpeech.current = speak(WELCOME_TEXT, {
        onStart: () => {
          if (settled || runId.current !== id) return;
          settled = true;
          anim.current.speaking = true;
          setAudio("playing");
        },
        onBoundary: () => {
          anim.current.lastBoundary = nowSeconds();
        },
        onEnd: () => {
          settled = true;
          finishSpeaking(id);
        },
        onError: (reason) => {
          if (reason === "interrupted" || reason === "canceled") {
            settled = true;
            finishSpeaking(id);
          } else if (settled) {
            console.warn(`Pranexa welcome speech stopped early: ${reason}`);
            finishSpeaking(id);
          } else {
            fail(reason === "not-allowed" && !viaGesture ? "blocked" : "error", reason);
          }
        },
      });

      // Some browsers never fire an event at all when they refuse to speak.
      schedule(id, START_TIMEOUT_MS, () =>
        fail(viaGesture ? "error" : "blocked", "no-start"),
      );
    },
    [enter, finishSpeaking, schedule, speakSilently],
  );

  const start = useCallback(() => {
    clearAll();
    const id = runId.current;
    setAudio("pending");
    setAudioError(null);
    setStarted(true);
    setDone(false);
    enter("appear");

    const toWake = STAGE_MS.appear;
    const toWelcome = toWake + STAGE_MS.wake;
    const toSpeak = toWelcome + STAGE_MS.welcome;
    schedule(id, toWake, () => enter("wake"));
    schedule(id, toWelcome, () => enter("welcome"));
    schedule(id, toSpeak, () => beginSpeaking(id, false));
  }, [beginSpeaking, clearAll, enter, schedule]);

  // Called from a click, so the browser allows speech even if it blocked it
  // earlier. Jumps straight to the speaking stage and plays the full sentence.
  const hearAgain = useCallback(() => {
    clearAll();
    const id = runId.current;
    soundOnRef.current = true;
    setSoundOn(true);
    setStarted(true);
    setDone(false);
    beginSpeaking(id, true);
  }, [beginSpeaking, clearAll]);

  const skip = useCallback(() => {
    clearAll();
    enter("invite");
    setStarted(true);
    setDone(true);
  }, [clearAll, enter]);

  const toggleSound = useCallback(() => {
    const next = !soundOnRef.current;
    soundOnRef.current = next;
    setSoundOn(next);
    if (!next && cancelSpeech.current) {
      cancelSpeech.current();
      cancelSpeech.current = null;
      setAudio("muted");
      if (anim.current.stage === "speak") {
        const id = runId.current;
        schedule(id, anim.current.speaking ? 1500 : 800, () => finishSpeaking(id));
      }
    }
  }, [finishSpeaking, schedule]);

  useEffect(() => {
    if (!autoplay) return;
    const id = window.setTimeout(start, 0);
    return () => {
      window.clearTimeout(id);
      clearAll();
    };
  }, [autoplay, clearAll, start]);

  return {
    anim,
    stage,
    started,
    done,
    playing: started && !done,
    audio,
    audioError,
    soundOn,
    start,
    hearAgain,
    skip,
    toggleSound,
  };
}
