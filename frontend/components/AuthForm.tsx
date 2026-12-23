"use client";

import { useState, type FormEvent } from "react";
import Link from "next/link";
import PranexaLogo from "@/components/landing/PranexaLogo";
import { supabase } from "@/lib/supabase";

type AuthMode = "login" | "signup";

const inputClass =
  "w-full rounded-xl border border-white/15 bg-white/[0.06] px-3.5 py-3 text-sm text-white placeholder:text-slate-500 outline-none transition [color-scheme:dark] focus:border-violet-300 focus:ring-2 focus:ring-violet-400/40";

export default function AuthForm() {
  const [mode, setMode] = useState<AuthMode>("login");
  const [email, setEmail] = useState("");
  const [password, setPassword] = useState("");
  const [showPassword, setShowPassword] = useState(false);
  const [loading, setLoading] = useState(false);
  const [errorMessage, setErrorMessage] = useState("");
  const [successMessage, setSuccessMessage] = useState("");

  const handleSubmit = async (event: FormEvent<HTMLFormElement>) => {
    event.preventDefault();
    setLoading(true);
    setErrorMessage("");
    setSuccessMessage("");

    try {
      if (mode === "login") {
        const { error } = await supabase.auth.signInWithPassword({
          email,
          password,
        });

        if (error) {
          throw error;
        }

        setSuccessMessage("You are now logged in.");
      } else {
        const { data, error } = await supabase.auth.signUp({
          email,
          password,
        });

        if (error) {
          throw error;
        }

        setSuccessMessage(
          data.session
            ? "Your account was created and you are now logged in."
            : "Your account was created. Check your email to confirm your account."
        );
      }
    } catch (error) {
      setErrorMessage(
        error instanceof Error
          ? error.message
          : "Authentication failed. Please try again."
      );
    } finally {
      setLoading(false);
    }
  };

  const selectMode = (nextMode: AuthMode) => {
    setMode(nextMode);
    setErrorMessage("");
    setSuccessMessage("");
  };

  return (
    <main className="relative isolate flex min-h-screen items-center justify-center overflow-hidden bg-[#070b1f] px-5 py-10 text-slate-100 sm:py-14">
      <div
        aria-hidden="true"
        className="pointer-events-none absolute inset-0 -z-10 bg-[radial-gradient(ellipse_at_50%_0%,rgba(109,40,217,0.35),transparent_55%),radial-gradient(ellipse_at_85%_90%,rgba(34,211,238,0.12),transparent_50%),linear-gradient(to_bottom,#0b1235,#070b1f)]"
      />

      <div className="mx-auto grid w-full max-w-5xl items-center gap-12 lg:grid-cols-[1fr_26rem] lg:gap-20">
        <div
          aria-hidden="true"
          className="relative hidden h-[28rem] items-center justify-center lg:flex"
        >
          <div className="auth-glow absolute h-80 w-80 rounded-full bg-violet-600/40 blur-3xl" />
          <div className="auth-glow absolute -right-4 bottom-6 h-44 w-44 rounded-full bg-cyan-400/20 blur-3xl [animation-delay:1.2s]" />
          <div className="relative flex h-64 w-64 items-center justify-center rounded-full border border-violet-300/20 bg-gradient-to-br from-violet-500/20 to-transparent">
            <div className="absolute inset-6 rounded-full border border-cyan-300/20" />
            <div className="absolute inset-14 rounded-full border border-violet-300/25" />
            <PranexaLogo className="relative h-24 w-24 drop-shadow-[0_0_30px_rgba(139,92,246,0.7)]" />
          </div>
          {["Explain", "Learn", "Solve"].map((label, index) => (
            <span
              key={label}
              className="absolute rounded-full border border-white/15 bg-white/[0.06] px-3.5 py-1.5 text-xs font-medium text-violet-100 backdrop-blur"
              style={{
                top: ["8%", "46%", "84%"][index],
                left: ["8%", "-2%", "12%"][index],
              }}
            >
              {label}
            </span>
          ))}
        </div>

        <section className="auth-rise mx-auto w-full max-w-md">
          <Link
            href="/"
            className="mx-auto flex w-fit items-center gap-2.5 rounded-lg focus-visible:outline-2 focus-visible:outline-offset-4 focus-visible:outline-violet-300 lg:mx-0"
          >
            <PranexaLogo className="h-9 w-9" />
            <span className="text-lg font-semibold tracking-tight text-white">
              Pranexa
            </span>
          </Link>

          <h1 className="mt-8 text-center text-3xl font-semibold tracking-tight text-white sm:text-4xl lg:text-left">
            {mode === "login" ? "Welcome back." : "Create your account."}
          </h1>
          <p className="mt-2 text-center text-sm leading-6 text-slate-300 sm:text-base lg:text-left">
            {mode === "login"
              ? "Continue your journey of understanding."
              : "Start understanding difficult topics, step by step."}
          </p>

          <div className="mt-7 rounded-3xl border border-white/10 bg-white/[0.04] p-6 shadow-2xl shadow-violet-950/50 backdrop-blur sm:p-8">
            <div className="grid grid-cols-2 rounded-xl bg-black/25 p-1">
              <button
                type="button"
                onClick={() => selectMode("login")}
                disabled={loading}
                aria-pressed={mode === "login"}
                className={`rounded-lg px-4 py-2 text-sm font-medium transition focus-visible:outline-2 focus-visible:outline-violet-300 ${
                  mode === "login"
                    ? "bg-violet-500/30 text-white shadow-sm"
                    : "text-slate-300 hover:text-white"
                }`}
              >
                Login
              </button>
              <button
                type="button"
                onClick={() => selectMode("signup")}
                disabled={loading}
                aria-pressed={mode === "signup"}
                className={`rounded-lg px-4 py-2 text-sm font-medium transition focus-visible:outline-2 focus-visible:outline-violet-300 ${
                  mode === "signup"
                    ? "bg-violet-500/30 text-white shadow-sm"
                    : "text-slate-300 hover:text-white"
                }`}
              >
                Sign Up
              </button>
            </div>

            <form onSubmit={handleSubmit} className="mt-6 space-y-5">
              <div>
                <label
                  htmlFor="auth-email"
                  className="mb-1.5 block text-sm font-medium text-slate-200"
                >
                  Email
                </label>
                <input
                  id="auth-email"
                  type="email"
                  autoComplete="email"
                  placeholder="you@example.com"
                  required
                  value={email}
                  onChange={(event) => setEmail(event.target.value)}
                  className={`${inputClass} [&:user-invalid]:border-rose-400/70`}
                />
              </div>

              <div>
                <label
                  htmlFor="auth-password"
                  className="mb-1.5 block text-sm font-medium text-slate-200"
                >
                  Password
                </label>
                <div className="relative">
                  <input
                    id="auth-password"
                    type={showPassword ? "text" : "password"}
                    autoComplete={
                      mode === "login" ? "current-password" : "new-password"
                    }
                    required
                    value={password}
                    onChange={(event) => setPassword(event.target.value)}
                    className={`${inputClass} pr-16`}
                  />
                  <button
                    type="button"
                    onClick={() => setShowPassword((visible) => !visible)}
                    aria-pressed={showPassword}
                    aria-controls="auth-password"
                    className="absolute inset-y-1.5 right-1.5 rounded-lg px-3 text-xs font-medium text-violet-200 transition hover:bg-white/10 hover:text-white focus-visible:outline-2 focus-visible:outline-violet-300"
                  >
                    {showPassword ? "Hide" : "Show"}
                    <span className="sr-only"> password</span>
                  </button>
                </div>
              </div>

              {errorMessage && (
                <p
                  role="alert"
                  className="rounded-xl border border-rose-400/30 bg-rose-500/10 px-3.5 py-2.5 text-sm text-rose-200"
                >
                  {errorMessage}
                </p>
              )}
              {successMessage && (
                <p
                  role="status"
                  className="rounded-xl border border-emerald-400/30 bg-emerald-500/10 px-3.5 py-2.5 text-sm text-emerald-200"
                >
                  {successMessage}
                </p>
              )}

              <button
                type="submit"
                disabled={loading}
                aria-busy={loading}
                className="flex w-full items-center justify-center gap-2 rounded-xl bg-gradient-to-r from-violet-500 to-fuchsia-500 px-4 py-3 text-sm font-semibold text-white shadow-lg shadow-violet-900/40 transition hover:brightness-110 focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-violet-200 disabled:cursor-not-allowed disabled:opacity-70"
              >
                {loading && (
                  <span
                    aria-hidden="true"
                    className="h-4 w-4 animate-spin rounded-full border-2 border-white/40 border-t-white"
                  />
                )}
                {loading
                  ? mode === "login"
                    ? "Signing in..."
                    : "Creating account..."
                  : mode === "login"
                    ? "Sign In"
                    : "Create Account"}
              </button>
            </form>
          </div>

          <p className="mt-6 text-center text-xs text-slate-400 lg:text-left">
            <Link
              href="/"
              className="underline-offset-4 hover:text-slate-200 hover:underline focus-visible:outline-2 focus-visible:outline-violet-300"
            >
              Back to Pranexa home
            </Link>
          </p>
        </section>
      </div>
    </main>
  );
}
