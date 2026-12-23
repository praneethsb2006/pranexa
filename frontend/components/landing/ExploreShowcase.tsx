"use client";

import Link from "next/link";
import { useId, useState, type KeyboardEvent } from "react";

type ModeId = "explain" | "learn" | "solve";

type ModeExample = {
  id: ModeId;
  label: string;
  tagline: string;
  prompt: string;
  steps: { heading: string; body: string }[];
};

const MODES: ModeExample[] = [
  {
    id: "explain",
    label: "Explain",
    tagline: "Build intuition for a concept, then go deeper.",
    prompt: "Why is the sky blue?",
    steps: [
      {
        heading: "The big idea",
        body: "Sunlight looks white, but it is a mix of every colour.",
      },
      {
        heading: "What the air does",
        body: "Air molecules scatter short blue wavelengths far more than long red ones.",
      },
      {
        heading: "What you see",
        body: "Scattered blue light reaches your eyes from every direction, so the whole sky looks blue.",
      },
      {
        heading: "Going deeper",
        body: "At sunset the light crosses more air, the blue is scattered away, and the reds and oranges are left.",
      },
    ],
  },
  {
    id: "learn",
    label: "Learn",
    tagline: "Be taught a topic one step at a time.",
    prompt: "Teach me recursion.",
    steps: [
      {
        heading: "Step 1 — The idea",
        body: "A recursive function solves a problem by calling itself on a smaller version of the same problem.",
      },
      {
        heading: "Step 2 — The base case",
        body: "Every recursive function needs a base case: the point where it stops calling itself.",
      },
      {
        heading: "Step 3 — Try it",
        body: "factorial(4) = 4 × factorial(3). What do you think the base case should be?",
      },
      {
        heading: "Step 4 — Check",
        body: "factorial(0) = 1. Ready for the next idea: how the call stack keeps track of each call?",
      },
    ],
  },
  {
    id: "solve",
    label: "Solve",
    tagline: "Work through a problem with clear, checkable steps.",
    prompt: "Solve 2x + 6 = 14.",
    steps: [
      { heading: "Goal", body: "Find the value of x that makes the equation true." },
      { heading: "Step 1", body: "Subtract 6 from both sides: 2x = 8." },
      { heading: "Step 2", body: "Divide both sides by 2: x = 4." },
      { heading: "Check", body: "2(4) + 6 = 14, so x = 4 is correct." },
    ],
  },
];

export default function ExploreShowcase() {
  const baseId = useId();
  const [modeId, setModeId] = useState<ModeId>("explain");
  const [revealed, setRevealed] = useState(1);

  const mode = MODES.find((m) => m.id === modeId) ?? MODES[0];
  const allShown = revealed >= mode.steps.length;

  function selectMode(next: ModeId) {
    setModeId(next);
    setRevealed(1);
  }

  function handleTabKeyDown(event: KeyboardEvent<HTMLButtonElement>, index: number) {
    let nextIndex = index;
    if (event.key === "ArrowRight") nextIndex = (index + 1) % MODES.length;
    else if (event.key === "ArrowLeft") nextIndex = (index + MODES.length - 1) % MODES.length;
    else if (event.key === "Home") nextIndex = 0;
    else if (event.key === "End") nextIndex = MODES.length - 1;
    else return;

    event.preventDefault();
    const next = MODES[nextIndex].id;
    selectMode(next);
    document.getElementById(`${baseId}-tab-${next}`)?.focus();
  }

  return (
    <section
      id="explore"
      tabIndex={-1}
      aria-labelledby={`${baseId}-title`}
      className="mx-auto w-full max-w-7xl scroll-mt-8 px-5 py-16 outline-none sm:px-8 lg:py-24"
    >
      <p className="text-center text-xs font-semibold uppercase tracking-[0.2em] text-cyan-300">
        Explore
      </p>
      <h2
        id={`${baseId}-title`}
        className="mt-3 text-center text-3xl font-semibold tracking-tight text-white sm:text-4xl"
      >
        Three ways to understand anything
      </h2>
      <p className="mx-auto mt-4 max-w-2xl text-center text-slate-300">
        Pick a mode and step through an example. These are illustrations of how
        each mode teaches, not live answers.
      </p>

      <div className="mx-auto mt-10 max-w-3xl rounded-[2rem] border border-white/10 bg-gradient-to-br from-violet-500/[0.09] via-white/[0.03] to-cyan-400/[0.04] p-3 shadow-2xl shadow-black/20 sm:p-5">
        <div
          role="tablist"
          aria-label="Pranexa modes"
          className="grid grid-cols-3 gap-1 rounded-2xl border border-white/10 bg-[#080e27]/80 p-1.5 sm:gap-2"
        >
          {MODES.map((m, index) => {
            const selected = m.id === modeId;
            return (
              <button
                key={m.id}
                role="tab"
                type="button"
                id={`${baseId}-tab-${m.id}`}
                aria-selected={selected}
                aria-controls={`${baseId}-panel`}
                tabIndex={selected ? 0 : -1}
                onClick={() => selectMode(m.id)}
                onKeyDown={(event) => handleTabKeyDown(event, index)}
                className={`min-h-11 rounded-xl px-2 py-2.5 text-sm font-semibold transition-colors focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-violet-300 motion-reduce:transition-none ${
                  selected
                    ? "bg-gradient-to-r from-violet-500 to-fuchsia-500 text-white shadow-lg shadow-violet-900/40"
                    : "text-slate-300 hover:bg-white/10"
                }`}
              >
                {m.label}
              </button>
            );
          })}
        </div>

        <div
          role="tabpanel"
          id={`${baseId}-panel`}
          aria-labelledby={`${baseId}-tab-${mode.id}`}
          className="mt-3 rounded-2xl border border-white/[0.08] bg-[#0a1028]/80 p-5 sm:p-8"
        >
          <p className="text-sm text-slate-300">{mode.tagline}</p>

          <p className="ml-auto mt-5 w-fit max-w-[90%] rounded-2xl rounded-br-md bg-violet-500/25 px-4 py-3 text-sm text-violet-50">
            {mode.prompt}
          </p>

          <ol className="mt-4 space-y-3" aria-live="polite">
            {mode.steps.slice(0, revealed).map((step, index) => (
              <li
                key={`${mode.id}-${index}`}
                className="max-w-[95%] rounded-2xl rounded-bl-md border border-white/10 bg-white/[0.05] px-4 py-3"
              >
                <p className="text-xs font-semibold uppercase tracking-wide text-cyan-300">
                  {step.heading}
                </p>
                <p className="mt-1 text-sm leading-6 text-slate-100">{step.body}</p>
              </li>
            ))}
          </ol>

          <div className="mt-6 flex flex-wrap items-center gap-3">
            {!allShown ? (
              <button
                type="button"
                onClick={() => setRevealed((n) => n + 1)}
                className="rounded-xl bg-gradient-to-r from-violet-500 to-fuchsia-500 px-4 py-2.5 text-sm font-semibold text-white transition hover:from-violet-400 hover:to-fuchsia-400 focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-violet-200"
              >
                Show next step
              </button>
            ) : (
              <Link
                href="/chat"
                className="rounded-xl bg-gradient-to-r from-violet-500 to-fuchsia-500 px-4 py-2.5 text-sm font-semibold text-white transition hover:from-violet-400 hover:to-fuchsia-400 focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-violet-200"
              >
                Try {mode.label} mode in the chat
              </Link>
            )}
            {revealed > 1 && (
              <button
                type="button"
                onClick={() => setRevealed(1)}
                className="rounded-xl border border-white/15 px-4 py-2.5 text-sm font-medium text-slate-200 transition hover:bg-white/10 focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-violet-300"
              >
                Start over
              </button>
            )}
            <span className="text-xs text-slate-400 sm:ml-auto">
              Step {revealed} of {mode.steps.length}
            </span>
          </div>
        </div>
      </div>
    </section>
  );
}
