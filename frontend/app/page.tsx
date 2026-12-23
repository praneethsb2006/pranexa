import Link from "next/link";
import PranexaLogo from "@/components/landing/PranexaLogo";
import ExploreShowcase from "@/components/landing/ExploreShowcase";
import TutorStage from "@/components/tutor/TutorStage";

const features = [
  {
    number: "01",
    title: "Intuition first",
    description:
      "Pranexa starts with the big idea, then adds accurate detail at the depth you ask for.",
  },
  {
    number: "02",
    title: "Learns where you are",
    description:
      "Lessons build step by step and adapt to what you already understand.",
  },
  {
    number: "03",
    title: "Worked solutions",
    description:
      "See the goal, the useful reasoning steps, and a check of the result where possible.",
  },
  {
    number: "04",
    title: "Conversations that continue",
    description:
      "Your history is saved to your account, so you can pick a topic up again later.",
  },
];

const steps = [
  {
    title: "Create your account",
    description: "Sign up with your email to keep your conversations private to you.",
  },
  {
    title: "Pick a mode",
    description: "Choose Explain, Learn or Solve to match what you need right now.",
  },
  {
    title: "Ask anything",
    description: "Ask about a topic or a problem and keep the conversation going.",
  },
];

const primaryButton =
  "inline-flex min-h-11 items-center justify-center rounded-xl bg-gradient-to-r from-violet-500 to-fuchsia-500 px-5 py-3 text-sm font-semibold text-white shadow-lg shadow-violet-900/40 transition-colors hover:from-violet-400 hover:to-fuchsia-400 focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-violet-300 motion-reduce:transition-none";

const secondaryButton =
  "inline-flex min-h-11 items-center justify-center rounded-xl border border-white/15 bg-white/5 px-4 py-2.5 text-sm font-medium text-slate-100 transition-colors hover:bg-white/10 focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-violet-300 motion-reduce:transition-none";

export default function LandingPage() {
  return (
    <div className="relative min-h-screen overflow-x-clip bg-[#070b1f] font-sans text-slate-100">
      <div aria-hidden="true" className="pointer-events-none absolute inset-x-0 top-0 h-[900px] bg-[radial-gradient(ellipse_at_75%_5%,rgba(124,58,237,0.22),transparent_50%),radial-gradient(ellipse_at_5%_35%,rgba(34,211,238,0.08),transparent_40%)]" />

      <header className="relative z-10 border-b border-white/[0.07]">
        <div className="mx-auto flex w-full max-w-7xl flex-wrap items-center justify-between gap-x-4 px-5 pt-4 sm:px-8 lg:flex-nowrap lg:py-4">
          <Link href="/" className="flex shrink-0 items-center gap-2.5 rounded-lg focus-visible:outline-2 focus-visible:outline-offset-4 focus-visible:outline-violet-300" aria-label="Pranexa home">
            <PranexaLogo className="h-9 w-9" />
            <span className="text-lg font-semibold tracking-tight">Pranexa</span>
          </Link>
          <nav aria-label="Primary" className="order-3 flex w-full items-center gap-5 overflow-x-auto py-3 text-sm text-slate-300 sm:gap-7 lg:order-2 lg:w-auto lg:justify-center lg:py-0">
            <a href="#features" className="shrink-0 rounded-md py-2 transition-colors hover:text-white focus-visible:outline-2 focus-visible:outline-violet-300 motion-reduce:transition-none">Features</a>
            <a href="#explore" className="shrink-0 rounded-md py-2 transition-colors hover:text-white focus-visible:outline-2 focus-visible:outline-violet-300 motion-reduce:transition-none">Explore</a>
            <a href="#how-it-works" className="shrink-0 rounded-md py-2 transition-colors hover:text-white focus-visible:outline-2 focus-visible:outline-violet-300 motion-reduce:transition-none">How it works</a>
          </nav>
          <div className="order-2 flex shrink-0 items-center gap-2 lg:order-3">
            <Link href="/chat" className={secondaryButton}>Sign in</Link>
            <Link href="/chat" className={`${primaryButton} !px-4`}>Get Started</Link>
          </div>
        </div>
      </header>

      <main className="relative z-10">
        <section className="mx-auto grid w-full max-w-7xl items-center gap-10 px-5 pb-16 pt-12 sm:px-8 sm:pt-16 lg:grid-cols-[1fr_0.95fr] lg:gap-16 lg:pb-24 lg:pt-20">
          <div className="min-w-0">
            <p className="inline-flex items-center gap-2 rounded-full border border-violet-400/25 bg-violet-500/10 px-4 py-2 text-xs font-medium text-violet-200">
              <span className="h-1.5 w-1.5 rounded-full bg-cyan-300" />
              Your AI learning companion
            </p>
            <h1 className="mt-5 max-w-2xl text-3xl font-semibold leading-[1.12] tracking-tight text-white sm:mt-6 sm:text-5xl xl:text-6xl">
              Don&apos;t just get answers.{" "}
              <span className="bg-gradient-to-r from-violet-300 via-fuchsia-300 to-cyan-300 bg-clip-text text-transparent">Understand everything.</span>
            </h1>
            <p className="mt-5 max-w-xl text-base leading-7 text-slate-300 sm:mt-6 sm:text-lg sm:leading-8">
              Turn difficult topics into clear, step-by-step explanations.
              Learn at your own pace and build understanding that lasts.
            </p>
            <div className="mt-6 flex flex-wrap gap-3 sm:mt-8">
              <Link href="/chat" className={primaryButton}>Start learning <span aria-hidden="true" className="ml-3">↗</span></Link>
              <a href="#explore" className={secondaryButton}>Explore how it works</a>
            </div>
            <p className="mt-6 text-sm text-slate-400">Explain concepts. Learn step by step. Solve with confidence.</p>
          </div>
          <div className="min-w-0">
            <TutorStage />
          </div>
        </section>

        <section
          id="features"
          className="mx-auto w-full max-w-7xl scroll-mt-8 px-5 py-16 sm:px-8 lg:py-24"
        >
          <p className="text-xs font-semibold uppercase tracking-[0.2em] text-cyan-300">Made for understanding</p>
          <h2 className="mt-4 max-w-2xl text-3xl font-semibold tracking-tight text-white sm:text-4xl">
            Built to help you actually learn
          </h2>
          <p className="mt-4 max-w-2xl leading-7 text-slate-300">
            A thoughtful learning companion for the questions, ideas and challenges that matter to you.
          </p>
          <div className="mt-10 grid gap-4 sm:grid-cols-2 lg:grid-cols-4">
            {features.map((feature) => (
              <article
                key={feature.title}
                className="flex h-full flex-col rounded-2xl border border-white/10 bg-gradient-to-b from-white/[0.07] to-white/[0.02] p-6"
              >
                <span aria-hidden="true" className="mb-8 flex h-10 w-10 items-center justify-center rounded-xl border border-violet-300/20 bg-violet-400/10 text-xs font-semibold text-violet-200">{feature.number}</span>
                <h3 className="text-base font-semibold text-white">{feature.title}</h3>
                <p className="mt-3 text-sm leading-6 text-slate-300">
                  {feature.description}
                </p>
              </article>
            ))}
          </div>
        </section>

        <ExploreShowcase />

        <section
          id="how-it-works"
          className="mx-auto w-full max-w-7xl scroll-mt-8 px-5 py-16 sm:px-8 lg:py-24"
        >
          <p className="text-xs font-semibold uppercase tracking-[0.2em] text-cyan-300">A simple way to start</p>
          <h2 className="mt-4 text-3xl font-semibold tracking-tight text-white sm:text-4xl">
            From a question to clarity
          </h2>
          <p className="mt-4 max-w-2xl leading-7 text-slate-300">How it works: three steps to make your next question a starting point.</p>
          <ol className="mt-10 grid gap-4 md:grid-cols-3">
            {steps.map((step, index) => (
              <li
                key={step.title}
                className="rounded-2xl border border-white/10 bg-white/[0.04] p-6 sm:p-8"
              >
                <span className="flex h-8 w-8 items-center justify-center rounded-full bg-violet-500/25 text-sm font-semibold text-violet-100">
                  {String(index + 1).padStart(2, "0")}
                </span>
                <h3 className="mt-4 text-base font-semibold">{step.title}</h3>
                <p className="mt-2 text-sm leading-6 text-slate-300">
                  {step.description}
                </p>
              </li>
            ))}
          </ol>
        </section>

        <section className="mx-auto w-full max-w-6xl px-5 pb-24 pt-8 sm:px-8">
          <div className="rounded-3xl border border-violet-400/25 bg-gradient-to-br from-violet-600/30 via-[#0d1230] to-fuchsia-600/20 px-6 py-16 text-center sm:px-12">
            <h2 className="mx-auto max-w-2xl text-3xl font-semibold tracking-tight sm:text-4xl">
              Ready to understand it for real?
            </h2>
            <p className="mx-auto mt-4 max-w-xl text-slate-300">
              Create an account and ask your first question.
            </p>
            <div className="mt-8 flex justify-center">
              <Link href="/chat" className={primaryButton}>
                Get Started
              </Link>
            </div>
          </div>
        </section>
      </main>

      <footer className="relative z-10 border-t border-white/10">
        <div className="mx-auto flex w-full max-w-7xl flex-col gap-6 px-5 py-10 text-sm text-slate-400 sm:flex-row sm:items-end sm:justify-between sm:px-8">
          <div>
            <Link href="/" className="inline-flex items-center gap-2.5 rounded-md focus-visible:outline-2 focus-visible:outline-offset-4 focus-visible:outline-violet-300">
              <PranexaLogo className="h-7 w-7" />
              <span className="font-medium text-slate-200">Pranexa</span>
            </Link>
            <p className="mt-3 max-w-sm leading-6">An AI learning assistant that makes difficult topics easy to understand.</p>
          </div>
          <nav aria-label="Footer" className="flex flex-wrap gap-x-6 gap-y-3">
            <a href="#features" className="hover:text-white focus-visible:outline-2 focus-visible:outline-violet-300">Features</a>
            <a href="#explore" className="hover:text-white focus-visible:outline-2 focus-visible:outline-violet-300">Explore</a>
            <a href="#how-it-works" className="hover:text-white focus-visible:outline-2 focus-visible:outline-violet-300">How it works</a>
            <Link href="/chat" className="hover:text-white focus-visible:outline-2 focus-visible:outline-violet-300">Start learning</Link>
          </nav>
        </div>
      </footer>
    </div>
  );
}
