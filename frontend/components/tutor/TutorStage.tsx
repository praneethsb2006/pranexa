"use client";

import dynamic from "next/dynamic";
import Link from "next/link";
import { Component, useState, useSyncExternalStore, type ReactNode } from "react";
import PranexaLogo from "@/components/landing/PranexaLogo";
import { isSpeechSupported } from "./speech";
import { STAGES, WELCOME_TEXT } from "./types";
import { useWelcomeSequence } from "./useWelcomeSequence";

const TutorScene = dynamic(() => import("./TutorScene"), {
  ssr: false,
  loading: () => (
    <div className="absolute inset-0 grid place-items-center" aria-hidden="true">
      <span className="h-20 w-20 animate-pulse rounded-full bg-violet-500/40 blur-2xl motion-reduce:animate-none" />
    </div>
  ),
});

class SceneBoundary extends Component<
  { onError: () => void; children: ReactNode },
  { failed: boolean }
> {
  state = { failed: false };
  static getDerivedStateFromError() {
    return { failed: true };
  }
  componentDidCatch() {
    this.props.onError();
  }
  render() {
    return this.state.failed ? null : this.props.children;
  }
}

const REDUCED_MOTION = "(prefers-reduced-motion: reduce)";

const subscribeReducedMotion = (callback: () => void) => {
  const query = window.matchMedia(REDUCED_MOTION);
  query.addEventListener("change", callback);
  return () => query.removeEventListener("change", callback);
};
const getReducedMotion = () => window.matchMedia(REDUCED_MOTION).matches;

let webglSupport: boolean | null = null;
function getWebGLSupport() {
  if (webglSupport === null) {
    try {
      const canvas = document.createElement("canvas");
      webglSupport = Boolean(canvas.getContext("webgl2") || canvas.getContext("webgl"));
    } catch {
      webglSupport = false;
    }
  }
  return webglSupport;
}

function getLowEndDevice() {
  const nav = navigator as Navigator & { deviceMemory?: number };
  return navigator.hardwareConcurrency <= 2 || (nav.deviceMemory ?? 8) <= 2;
}

const never = () => () => {};

const controlButton =
  "inline-flex min-h-10 items-center gap-2 rounded-full border border-white/15 bg-[#0a1030]/70 px-3.5 py-2 text-xs font-medium text-slate-100 transition-colors hover:bg-white/10 focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-violet-300 motion-reduce:transition-none";

function SpeakerIcon({ muted }: { muted: boolean }) {
  return (
    <svg viewBox="0 0 24 24" className="h-4 w-4" fill="none" stroke="currentColor" strokeWidth="2" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true">
      <path d="M11 5 6 9H3v6h3l5 4V5Z" />
      {muted ? (
        <path d="m16 9 5 6m0-6-5 6" />
      ) : (
        <path d="M15.5 8.5a5 5 0 0 1 0 7M18.5 5.5a9 9 0 0 1 0 13" />
      )}
    </svg>
  );
}

function SoundBars() {
  return (
    <span className="flex h-4 items-end gap-0.5" aria-hidden="true">
      {[0, 1, 2].map((i) => (
        <span
          key={i}
          className="w-0.5 animate-pulse rounded-full bg-white motion-reduce:animate-none"
          style={{ height: `${10 + i * 3}px`, animationDelay: `${i * 140}ms` }}
        />
      ))}
    </span>
  );
}

function scrollToExplore() {
  const target = document.getElementById("explore");
  if (!target) return;
  const reduced = window.matchMedia(REDUCED_MOTION).matches;
  target.scrollIntoView({ behavior: reduced ? "auto" : "smooth", block: "start" });
  target.focus({ preventScroll: true });
}

export default function TutorStage() {
  const reducedMotion = useSyncExternalStore(subscribeReducedMotion, getReducedMotion, () => false);
  const webgl = useSyncExternalStore(never, getWebGLSupport, () => true);
  const lowEnd = useSyncExternalStore(never, getLowEndDevice, () => false);
  const speechSupported = useSyncExternalStore(never, isSpeechSupported, () => true);

  const [forced3D, setForced3D] = useState(false);
  const [sceneFailed, setSceneFailed] = useState(false);
  const [sceneReady, setSceneReady] = useState(false);

  const canRun3D = webgl && !sceneFailed && (!lowEnd || forced3D);
  const intendsAutoplay = canRun3D && !reducedMotion;

  const seq = useWelcomeSequence(intendsAutoplay && sceneReady);

  const showOptions = seq.done || (!intendsAutoplay && !seq.playing);
  const showCaption =
    (seq.started && (seq.stage === "speak" || seq.stage === "invite")) ||
    (!intendsAutoplay && !seq.started);
  const activeStage = seq.started || intendsAutoplay ? seq.stage : "invite";
  const activeIndex = STAGES.findIndex((s) => s.id === activeStage);
  const animated = canRun3D && (!reducedMotion || seq.playing);

  const audioMessage = (() => {
    switch (seq.audio) {
      case "blocked":
        return "Your browser blocked automatic sound. Click Hear Welcome to listen.";
      case "starting":
        return "Starting the voice…";
      case "playing":
        return "Speaking now.";
      case "done":
        return "Finished speaking. Click Hear Welcome to hear it again.";
      case "muted":
        return "Sound is off. Click Hear Welcome to turn it on and listen.";
      case "unsupported":
        return "This browser can't speak aloud, so here are captions.";
      case "error":
        return seq.audioError === "no-start"
          ? "The browser didn't start speaking. Check your volume and system voices, then click Hear Welcome."
          : `Speech couldn't play (${seq.audioError}). Check your volume, then click Hear Welcome.`;
      default:
        return null;
    }
  })();
  const hearBusy = seq.audio === "starting" || seq.audio === "playing";
  const hearLabel =
    seq.audio === "starting"
      ? "Starting voice…"
      : seq.audio === "playing"
        ? "Speaking…"
        : seq.audio === "done"
          ? "Hear welcome again"
          : "Hear Welcome";

  return (
    <section
      aria-label="Meet your Pranexa tutor"
      className="relative isolate mx-auto w-full max-w-xl overflow-hidden rounded-[2rem] border border-white/10 bg-[radial-gradient(ellipse_at_50%_30%,rgba(109,40,217,0.32),transparent_60%),linear-gradient(to_bottom,#10173a,#080d24)] shadow-2xl shadow-violet-950/50"
    >
      <div className="flex items-center justify-between gap-4 border-b border-white/[0.07] px-5 py-4">
        <p className="text-sm font-semibold text-slate-100">Meet your tutor</p>
        <ol aria-label="Welcome progress" className="flex items-center gap-1.5">
          {STAGES.map((s, i) => {
            const current = i === activeIndex;
            const passed = i < activeIndex || (seq.done && !current);
            return (
              <li key={s.id} aria-current={current ? "step" : undefined} className={`h-1.5 w-5 rounded-full ${current ? "bg-cyan-300" : passed ? "bg-violet-300" : "bg-slate-600"}`}>
                <span className="sr-only">{s.label}</span>
              </li>
            );
          })}
        </ol>
      </div>
      <div className="relative h-60 sm:h-72">
        {canRun3D ? (
        <div
          className="absolute inset-0"
          role="img"
          aria-label="Animated 3D Pranexa tutor character"
        >
          <SceneBoundary onError={() => setSceneFailed(true)}>
            <TutorScene
              anim={seq.anim}
              animated={animated}
              onContextLost={() => setSceneFailed(true)}
              onReady={() => setSceneReady(true)}
            />
          </SceneBoundary>
        </div>
      ) : (
        <div className="absolute inset-0 grid place-items-center px-6 text-center">
          <div className="max-w-sm">
            <div className="relative mx-auto h-20 w-20">
              <div className="absolute inset-0 rounded-full bg-violet-500/40 blur-2xl" />
              <PranexaLogo className="relative h-20 w-20" />
            </div>
            <p className="mt-3 text-sm leading-6 text-slate-300">
              {webgl && lowEnd && !forced3D && !sceneFailed
                ? "The 3D tutor is paused on this device to keep the page fast."
                : "The 3D tutor can't run in this browser, so you're seeing the simple version."}
            </p>
            {webgl && lowEnd && !forced3D && !sceneFailed && (
              <button type="button" onClick={() => setForced3D(true)} className={`${controlButton} mt-4`}>
                Load the 3D tutor anyway
              </button>
            )}
          </div>
        </div>
        )}
      </div>
      <div className="space-y-4 border-t border-white/[0.07] bg-[#080e27]/80 p-4 sm:p-5">
        <div className="flex flex-wrap items-center gap-2">
        {speechSupported && (
          <button
            type="button"
            onClick={seq.hearAgain}
            disabled={hearBusy}
            aria-busy={hearBusy}
            className="inline-flex min-h-10 items-center gap-2 rounded-full bg-gradient-to-r from-violet-600 to-fuchsia-600 px-4 py-2 text-xs font-semibold text-white shadow-lg shadow-violet-900/50 transition-colors hover:from-violet-500 hover:to-fuchsia-500 focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-cyan-200 disabled:cursor-default disabled:opacity-70 motion-reduce:transition-none"
          >
            {seq.audio === "playing" ? <SoundBars /> : <SpeakerIcon muted={false} />}
            <span>{hearLabel}</span>
          </button>
        )}
        <button
          type="button"
          onClick={seq.toggleSound}
          aria-pressed={!seq.soundOn}
          className={controlButton}
        >
          <SpeakerIcon muted={!seq.soundOn} />
          <span>{seq.soundOn ? "Sound on" : "Sound off"}</span>
        </button>
        {seq.playing && (
          <button type="button" onClick={seq.skip} className={controlButton}>
            Skip intro
          </button>
        )}
        {canRun3D && !seq.playing && (
          <button type="button" onClick={seq.start} className={controlButton}>
            {seq.started || !reducedMotion ? "Replay welcome" : "Play welcome"}
          </button>
        )}
        </div>

        <div aria-live="polite">
          {showCaption && <p className="text-sm font-medium leading-6 text-white">{WELCOME_TEXT}</p>}
          {showCaption && audioMessage && (
            <p className="mt-2 text-xs leading-5 text-slate-300">{audioMessage}</p>
          )}
        </div>

        {showOptions && <div className="grid grid-cols-1 gap-2 min-[400px]:grid-cols-2">
        <a
          href="#explore"
          onClick={(event) => {
            event.preventDefault();
            scrollToExplore();
          }}
          className="flex min-w-0 flex-col rounded-xl border border-cyan-300/30 bg-[#0a1b3a]/70 px-4 py-3 text-left transition-colors hover:border-cyan-200/60 hover:bg-[#0c2448]/80 focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-cyan-200 motion-reduce:transition-none"
        >
          <span className="text-sm font-semibold text-cyan-100">Explore</span>
          <span className="mt-0.5 text-xs leading-4 text-slate-300">See how Explain, Learn and Solve work</span>
        </a>
        <Link
          href="/chat"
          className="flex min-w-0 flex-col rounded-xl bg-gradient-to-br from-violet-600 to-fuchsia-600 px-4 py-3 text-left shadow-lg shadow-violet-900/50 transition-colors hover:from-violet-500 hover:to-fuchsia-500 focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-violet-200 motion-reduce:transition-none"
        >
          <span className="text-sm font-semibold text-white">Start Learning</span>
          <span className="mt-0.5 text-xs leading-4 text-violet-50/90">Open the Pranexa chat</span>
        </Link>
        </div>}
      </div>
    </section>
  );
}
