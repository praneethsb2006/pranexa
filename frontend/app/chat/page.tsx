"use client";

import { useCallback, useEffect, useRef, useState } from "react";
import ReactMarkdown from "react-markdown";
import remarkGfm from "remark-gfm";
import type { Session } from "@supabase/supabase-js";
import AuthForm from "@/components/AuthForm";
import {
  ApiConfigurationError,
  authenticatedFetch,
  getApiUrl,
} from "@/lib/api";
import { supabase } from "@/lib/supabase";

type ChatMode = "explain" | "learn" | "solve";

type Message = {
  id: string;
  role: "user" | "assistant";
  content: string;
};

type ChatResponse = {
  response?: string;
  mode?: string;
  conversation_id?: string;
};

type Conversation = {
  id: string;
  title: string;
  created_at: string;
};
const modeLabels: Record<ChatMode, string> = {
  explain: "Explain mode",
  learn: "Learn mode",
  solve: "Solve mode",
};

// Presentation only: each study mode gets its own accent colour.
const modeStyles: Record<ChatMode, { active: string; card: string; icon: string }> = {
  explain: {
    active: "bg-cyan-400/20 text-cyan-100 ring-1 ring-cyan-300/40",
    card: "border-cyan-300/50 bg-cyan-400/[0.08] shadow-lg shadow-cyan-950/30",
    icon: "bg-cyan-400/15 text-cyan-200",
  },
  learn: {
    active: "bg-violet-400/25 text-violet-100 ring-1 ring-violet-300/40",
    card: "border-violet-300/50 bg-violet-400/[0.10] shadow-lg shadow-violet-950/40",
    icon: "bg-violet-400/20 text-violet-200",
  },
  solve: {
    active: "bg-indigo-400/25 text-indigo-100 ring-1 ring-indigo-300/40",
    card: "border-indigo-300/50 bg-indigo-400/[0.10] shadow-lg shadow-indigo-950/40",
    icon: "bg-indigo-400/20 text-indigo-200",
  },
};

export default function Home() {
  const [message, setMessage] = useState("");
  const [messages, setMessages] = useState<Message[]>([]);
  const [loading, setLoading] = useState(false);
  const [sendError, setSendError] = useState<string | null>(null);
  const [mode, setMode] = useState<ChatMode>("explain");
  const [sessionLoading, setSessionLoading] = useState(true);
  const [session, setSession] = useState<Session | null>(null);
  const [profileMenuOpen, setProfileMenuOpen] = useState(false);
  const [mobileDrawerOpen, setMobileDrawerOpen] = useState(false);
  const [signOutLoading, setSignOutLoading] = useState(false);
  const [signOutError, setSignOutError] = useState<string | null>(null);
  const [deleteAccountLoading, setDeleteAccountLoading] = useState(false);
  const [deleteAccountError, setDeleteAccountError] = useState<string | null>(null);

  // ---------------------------------------------------------
  // Conversation ID
  // ---------------------------------------------------------
  const [conversationId, setConversationId] = useState<string | null>(null);
  const [conversations, setConversations] = useState<Conversation[]>([]);
  const [conversationsLoading, setConversationsLoading] = useState(true);
  const [conversationListReloadKey, setConversationListReloadKey] = useState(0);
  const [conversationListError, setConversationListError] = useState<string | null>(null);
  const [conversationMessagesLoading, setConversationMessagesLoading] = useState(false);
  const [conversationLoadError, setConversationLoadError] = useState<string | null>(null);
  const conversationLoadGeneration = useRef(0);
  const conversationListRequestGeneration = useRef(0);
  const lifecycleRequestIdRef = useRef<string | null>(null);
  const lifecycleRequestPayloadRef = useRef<{
    requestId: string;
    message: string;
    mode: ChatMode;
    conversationId: string | null;
  } | null>(null);
  const sessionUserIdRef = useRef<string | null>(null);
  const authGenerationRef = useRef(0);
  const profileMenuRef = useRef<HTMLDivElement | null>(null);
  const profileButtonRef = useRef<HTMLButtonElement | null>(null);
  const mobileMenuButtonRef = useRef<HTMLButtonElement | null>(null);

  useEffect(() => {
    let isMounted = true;
    let receivedAuthState = false;

    const initializeSession = async () => {
      const {
        data: { session: activeSession },
      } = await supabase.auth.getSession();

      if (!isMounted || receivedAuthState) {
        return;
      }

      sessionUserIdRef.current = activeSession?.user.id ?? null;
      setSession(activeSession);
      setSessionLoading(false);
    };

    void initializeSession();

    const {
      data: { subscription },
    } = supabase.auth.onAuthStateChange((_event, nextSession) => {
      if (!isMounted) {
        return;
      }

      receivedAuthState = true;
      const nextUserId = nextSession?.user.id ?? null;
      if (sessionUserIdRef.current !== nextUserId) {
        sessionUserIdRef.current = nextUserId;
        authGenerationRef.current += 1;
        conversationListRequestGeneration.current += 1;
        conversationLoadGeneration.current += 1;
        lifecycleRequestIdRef.current = null;
        lifecycleRequestPayloadRef.current = null;
        setMessages([]);
        setMessage("");
        lifecycleRequestIdRef.current = null;
        lifecycleRequestPayloadRef.current = null;
        lifecycleRequestIdRef.current = null;
        lifecycleRequestPayloadRef.current = null;
        setConversationId(null);
        setConversations([]);
        setConversationsLoading(Boolean(nextSession));
        setConversationListError(null);
        setConversationMessagesLoading(false);
        setConversationLoadError(null);
        setSendError(null);
        setLoading(false);
        setProfileMenuOpen(false);
        setMobileDrawerOpen(false);
        setSignOutError(null);
      } else if (!nextSession) {
        setConversationsLoading(false);
      }

      setSession(nextSession);
      setSessionLoading(false);
    });

    return () => {
      isMounted = false;
      subscription.unsubscribe();
    };
  }, []);

  useEffect(() => {
    if (!profileMenuOpen) {
      return;
    }

    const handlePointerDown = (event: PointerEvent) => {
      if (
        !signOutLoading &&
        event.target instanceof Node &&
        !profileMenuRef.current?.contains(event.target)
      ) {
        setProfileMenuOpen(false);
      }
    };

    const handleKeyDown = (event: KeyboardEvent) => {
      if (event.key === "Escape" && !signOutLoading) {
        setProfileMenuOpen(false);
        profileButtonRef.current?.focus();
      }
    };

    document.addEventListener("pointerdown", handlePointerDown);
    document.addEventListener("keydown", handleKeyDown);

    return () => {
      document.removeEventListener("pointerdown", handlePointerDown);
      document.removeEventListener("keydown", handleKeyDown);
    };
  }, [profileMenuOpen, signOutLoading]);

  const handleSignOut = async () => {
    setSignOutError(null);
    setSignOutLoading(true);

    try {
      const { error } = await supabase.auth.signOut();
      if (error) {
        setSignOutError("Unable to sign out. Please try again.");
        return;
      }

      setProfileMenuOpen(false);
    } catch {
      setSignOutError("Unable to sign out. Please try again.");
    } finally {
      setSignOutLoading(false);
    }
  };

  const handleDeleteAccount = async () => {
    if (
      deleteAccountLoading ||
      !window.confirm(
        "Delete your Pranexa account and all associated chat data? This cannot be undone."
      )
    ) {
      return;
    }

    setDeleteAccountError(null);
    setDeleteAccountLoading(true);

    try {
      const response = await fetch(
        `${process.env.NEXT_PUBLIC_API_URL || "http://127.0.0.1:8000"}/account`,
        {
          method: "DELETE",
          headers: {
            Authorization: `Bearer ${session?.access_token}`,
          },
        }
      );

      if (!response.ok) {
        const body = await response.json().catch(() => null);
        setDeleteAccountError(
          body?.error?.message || "Unable to delete your account. Please try again."
        );
        return;
      }

      await supabase.auth.signOut();
      window.location.assign("/");
    } catch {
      setDeleteAccountError("Unable to delete your account. Please try again.");
    } finally {
      setDeleteAccountLoading(false);
    }
  };

  const fetchConversations = useCallback(async (): Promise<Conversation[]> => {
    const response = await authenticatedFetch(
      getApiUrl("/conversations")
    );

    if (!response.ok) {
      throw new Error("Failed to load conversations");
    }

    const data = await response.json();
    return data.conversations ?? [];
  }, []);

  const sessionUserId = session?.user.id ?? null;

  useEffect(() => {
    if (!sessionUserId) {
      return;
    }

    const requestGeneration = ++conversationListRequestGeneration.current;
    const authGeneration = authGenerationRef.current;

    const loadConversations = async () => {
      setConversationListError(null);
      setConversationsLoading(true);

      try {
        const loadedConversations = await fetchConversations();
        if (
          requestGeneration === conversationListRequestGeneration.current &&
          authGeneration === authGenerationRef.current
        ) {
          setConversations(loadedConversations);
        }
      } catch (error) {
        if (
          requestGeneration === conversationListRequestGeneration.current &&
          authGeneration === authGenerationRef.current
        ) {
          setConversationListError(
            error instanceof ApiConfigurationError
              ? error.message
              : "Unable to load conversations. Check your connection and try again."
          );
        }
      } finally {
        if (
          requestGeneration === conversationListRequestGeneration.current &&
          authGeneration === authGenerationRef.current
        ) {
          setConversationsLoading(false);
        }
      }
    };

    void loadConversations();

    return () => {
      if (requestGeneration === conversationListRequestGeneration.current) {
        conversationListRequestGeneration.current += 1;
      }
    };
  }, [conversationListReloadKey, fetchConversations, sessionUserId]);

  const loadConversation = async (selectedConversationId: string) => {
    if (loading) {
      return;
    }

    const authGeneration = authGenerationRef.current;
    const requestGeneration = ++conversationLoadGeneration.current;
    setConversationMessagesLoading(true);
    setConversationLoadError(null);
    setSendError(null);
    setConversationId(selectedConversationId);
    setMessages([]);
    setMessage("");

    try {
      const response = await authenticatedFetch(
        getApiUrl(
          `/conversations/${encodeURIComponent(selectedConversationId)}/messages`
        )
      );

      if (!response.ok) {
        throw new Error(
          `Failed to load conversation (${response.status})`
        );
      }

      const data = await response.json();

      if (
        requestGeneration !== conversationLoadGeneration.current ||
        authGeneration !== authGenerationRef.current
      ) {
        return;
      }

      const loadedMessages: Message[] = (data.messages ?? []).map(
        (item: {
          id: string;
          role: "user" | "assistant";
          content: string;
        }) => ({
          id: item.id,
          role: item.role,
          content: item.content,
        })
      );

      setMessages(loadedMessages);
    } catch (error) {
      if (
        requestGeneration !== conversationLoadGeneration.current ||
        authGeneration !== authGenerationRef.current
      ) {
        return;
      }

      console.error("Failed to load conversation:", error);
      setConversationLoadError(
        error instanceof ApiConfigurationError
          ? error.message
          : "Unable to load conversation history. Please try again."
      );
    } finally {
      if (
        requestGeneration === conversationLoadGeneration.current &&
        authGeneration === authGenerationRef.current
      ) {
        setConversationMessagesLoading(false);
      }
    }
  };

  const textareaRef = useRef<HTMLTextAreaElement | null>(null);
  const messagesEndRef = useRef<HTMLDivElement | null>(null);

  useEffect(() => {
    messagesEndRef.current?.scrollIntoView({
      behavior: "smooth",
    });
  }, [messages, loading]);

  const handleSubmit = async (
    event?: React.FormEvent<HTMLFormElement>
  ) => {
    event?.preventDefault();

    const userMessage = message;

    if (
      !userMessage ||
      loading ||
      conversationMessagesLoading ||
      conversationLoadError
    ) {
      return;
    }

    const authGeneration = authGenerationRef.current;
    const previousPayload = lifecycleRequestPayloadRef.current;
    const payloadIsSame =
      previousPayload !== null &&
      previousPayload.requestId === lifecycleRequestIdRef.current &&
      previousPayload.message === userMessage &&
      previousPayload.mode === mode &&
      previousPayload.conversationId === conversationId;
    const requestId = payloadIsSame
      ? (lifecycleRequestIdRef.current as string)
      : crypto.randomUUID();
    lifecycleRequestIdRef.current = requestId;
    lifecycleRequestPayloadRef.current = {
      requestId,
      message: userMessage,
      mode,
      conversationId,
    };
    const userMessageObject: Message = {
      id: crypto.randomUUID(),
      role: "user",
      content: userMessage,
    };

    setMessages((currentMessages) => [
      ...currentMessages,
      userMessageObject,
    ]);

    setSendError(null);
    setLoading(true);
    let aiServiceErrorMessage: string | null = null;
    let responseStatus: number | null = null;

    try {
      const apiResponse = await authenticatedFetch(getApiUrl("/chat"), {
        method: "POST",
        headers: {
          "Content-Type": "application/json",
          Accept: "application/json",
        },
        body: JSON.stringify({
          request_id: requestId,
          message: userMessage,
          mode,
          conversation_id: conversationId,
        }),
      });

      if (!apiResponse.ok) {
        responseStatus = apiResponse.status;

        if (apiResponse.status === 503) {
          try {
            const errorData: { detail?: unknown } = await apiResponse.json();
            if (typeof errorData.detail === "string") {
              aiServiceErrorMessage = errorData.detail;
            }
          } catch (error) {
            console.error("Failed to read AI service error response:", error);
          }
        }

        throw new Error(
          `Backend returned status ${apiResponse.status}`
        );
      }

      if (authGeneration !== authGenerationRef.current) {
        return;
      }

      const data: ChatResponse = await apiResponse.json();
      if (authGeneration !== authGenerationRef.current) {
        return;
      }

      setMessage("");

      // -----------------------------------------------------
      // Save the conversation ID returned by the backend
      // -----------------------------------------------------

      if (data.conversation_id) {
        setConversationId(data.conversation_id);

        if (!conversationId) {
          setConversationListReloadKey((key) => key + 1);
        }
      }

      if (authGeneration !== authGenerationRef.current) {
        return;
      }

      const assistantMessage: Message = {
        id: crypto.randomUUID(),
        role: "assistant",
        content:
          data.response ||
          "I received your message, but I don't have a response yet.",
      };

      setMessages((currentMessages) => [
        ...currentMessages,
        assistantMessage,
      ]);
    } catch (error) {
      if (authGeneration !== authGenerationRef.current) {
        return;
      }

      console.error("Pranexa error:", error);

      setMessage(userMessage);
      setMessages((currentMessages) =>
        currentMessages.filter((item) => item.id !== userMessageObject.id)
      );

      const authenticationError =
        error instanceof Error &&
        (error.message === "Unable to retrieve the authentication session." ||
          error.message === "Authentication required. Please sign in and try again.");
      const apiConfigurationError = error instanceof ApiConfigurationError;

      setSendError(
        authenticationError || apiConfigurationError
          ? error.message
          : responseStatus !== null
            ? aiServiceErrorMessage ??
              `Pranexa could not process your request (HTTP ${responseStatus}). Please try again.`
            : "The request outcome could not be confirmed. Your message may or may not have been saved. Review the conversation before deciding whether to send it again."
      );
    } finally {
      if (authGeneration === authGenerationRef.current) {
        setLoading(false);
        textareaRef.current?.focus();
      }
    }
  };

  const handleTextareaKeyDown = (
    event: React.KeyboardEvent<HTMLTextAreaElement>
  ) => {
    if (event.key === "Enter" && !event.shiftKey) {
      event.preventDefault();

      if (!loading && message.trim()) {
        void handleSubmit();
      }
    }
  };

  const startNewChat = () => {
    if (loading) {
      return;
    }

    setMessages([]);
    setMessage("");
    setSendError(null);
    setMode("explain");

    // IMPORTANT:
    // A new chat must get a new conversation.
    conversationLoadGeneration.current += 1;
    setConversationMessagesLoading(false);
    setConversationLoadError(null);
    setConversationId(null);

    textareaRef.current?.focus();
  };

  const selectMode = (selectedMode: ChatMode) => {
    if (loading) {
      return;
    }

    setMode(selectedMode);
    textareaRef.current?.focus();
  };

  const closeMobileDrawer = useCallback(() => setMobileDrawerOpen(false), []);
  const hasMessages = messages.length > 0;

  if (sessionLoading) {
    return (
      <main className="flex min-h-screen items-center justify-center bg-[#070b1f] px-5 py-12 text-slate-100">
        <div className="text-sm font-medium text-slate-400">
          Loading Pranexa...
        </div>
      </main>
    );
  }

  if (!session) {
    return <AuthForm />;
  }

  return (
    <main className="min-h-screen bg-[#070b1f] text-slate-100 selection:bg-violet-500/40">
      {mobileDrawerOpen && (
        <MobileChatDrawer
          conversations={conversations}
          conversationsLoading={conversationsLoading}
          conversationListError={conversationListError}
          conversationId={conversationId}
          loading={loading}
          email={session.user.email}
          signOutLoading={signOutLoading}
          signOutError={signOutError}
          deleteAccountLoading={deleteAccountLoading}
          deleteAccountError={deleteAccountError}
          onDeleteAccount={() => void handleDeleteAccount()}
          triggerRef={mobileMenuButtonRef}
          onClose={closeMobileDrawer}
          onRetry={() => setConversationListReloadKey((key) => key + 1)}
          onNewChat={() => {
            closeMobileDrawer();
            startNewChat();
          }}
          onSelectConversation={(id) => {
            closeMobileDrawer();
            void loadConversation(id);
          }}
          onSignOut={() => void handleSignOut()}
        />
      )}
      <div className="flex min-h-screen bg-[radial-gradient(ellipse_at_70%_-10%,rgba(109,40,217,0.22),transparent_55%),radial-gradient(ellipse_at_0%_100%,rgba(37,99,235,0.12),transparent_50%)]">

        {/* SIDEBAR */}
        <aside className="hidden w-[272px] shrink-0 flex-col border-r border-white/[0.06] bg-[#050816]/90 px-4 py-5 backdrop-blur md:flex">

          {/* Logo */}
          <div className="mb-8 flex items-center gap-2.5 px-2">
            <div className="flex h-9 w-9 items-center justify-center rounded-xl bg-gradient-to-br from-violet-600 to-indigo-600 text-sm font-semibold text-white shadow-lg shadow-violet-950/60">
              P
            </div>

            <span className="text-lg font-semibold tracking-tight text-white">
              Pranexa
            </span>
          </div>

          {/* New Chat */}
          <button
            type="button"
            onClick={startNewChat}
            disabled={loading}
            className="mb-7 flex items-center gap-3 rounded-xl border border-violet-400/25 bg-violet-500/10 px-3 py-2.5 text-sm font-medium text-violet-100 transition hover:border-violet-300/50 hover:bg-violet-500/20 focus-visible:outline-2 focus-visible:outline-violet-300 disabled:cursor-not-allowed disabled:opacity-40"
          >
            <span className="text-lg leading-none">+</span>
            New chat
          </button>

          {/* Workspace */}
          <div className="mb-3 px-3 text-[11px] font-medium uppercase tracking-wider text-slate-500">
            Workspace
          </div>

          <nav className="space-y-1">

            <button
              type="button"
              className="flex w-full items-center gap-3 rounded-xl bg-white/[0.07] px-3 py-2.5 text-sm text-white focus-visible:outline-2 focus-visible:outline-violet-300"
            >
              <span className="text-violet-300">◉</span>
              Chats
            </button>

            <button
              type="button"
              className="flex w-full items-center gap-3 rounded-xl px-3 py-2.5 text-sm text-slate-300 transition hover:bg-white/[0.05] hover:text-white focus-visible:outline-2 focus-visible:outline-violet-300"
            >
              <span className="text-slate-500">□</span>
              Documents
            </button>

            <button
              type="button"
              onClick={() => selectMode("learn")}
              className={`flex w-full items-center gap-3 rounded-xl px-3 py-2.5 text-sm transition focus-visible:outline-2 focus-visible:outline-violet-300 ${
                mode === "learn"
                  ? "bg-white/[0.07] text-white"
                  : "text-slate-300 hover:bg-white/[0.05] hover:text-white"
              }`}
            >
              <span className="text-violet-300">✦</span>
              Learn
            </button>

          </nav>

          {/* Recent */}
          <div className="mt-8 px-3 text-[11px] font-medium uppercase tracking-wider text-slate-500">
            Recent
          </div>

          <div className="mt-3 min-h-0 flex-1 space-y-1 overflow-y-auto">
            {conversationsLoading ? (
              <div className="px-3 py-2 text-sm text-slate-500">
                Loading conversations...
              </div>
            ) : conversationListError ? (
              <div className="px-3 py-2">
                <p role="alert" className="text-sm text-rose-300">
                  {conversationListError}
                </p>
                <button
                  type="button"
                  onClick={() => setConversationListReloadKey((key) => key + 1)}
                  disabled={conversationsLoading}
                  className="mt-2 rounded-lg px-3 py-1.5 text-sm font-medium text-violet-200 transition hover:bg-white/[0.06] disabled:cursor-not-allowed disabled:opacity-50"
                >
                  Retry
                </button>
              </div>
            ) : conversations.length === 0 ? (
              <div className="px-3 py-2 text-sm text-slate-500">
                No conversations yet
              </div>
            ) : (
              conversations.map((conversation) => (
                <button
                  key={conversation.id}
                  type="button"
                  disabled={loading}
                  aria-current={conversationId === conversation.id ? "true" : undefined}
                  className={`w-full rounded-xl px-3 py-2 text-left text-sm transition focus-visible:outline-2 focus-visible:outline-violet-300 ${
                    conversationId === conversation.id
                      ? "bg-violet-500/15 text-white ring-1 ring-violet-400/30"
                      : "text-slate-300 hover:bg-white/[0.05] hover:text-white"
                  } disabled:cursor-not-allowed disabled:opacity-40`}
                  onClick={() => {
                    void loadConversation(conversation.id);
                  }}
                >
                  <div className="truncate">
                    {conversation.title || "Untitled conversation"}
                  </div>
                </button>
              ))
            )}
          </div>

          {/* Bottom */}
          <div className="mt-auto border-t border-white/[0.06] pt-4">
            <button
              type="button"
              className="flex w-full items-center gap-3 rounded-xl px-3 py-2.5 text-sm text-slate-300 transition hover:bg-white/[0.05] hover:text-white focus-visible:outline-2 focus-visible:outline-violet-300"
            >
              <span className="text-slate-500">⚙</span>
              Settings
            </button>
          </div>

        </aside>

        {/* MAIN CONTENT */}
        <section className="flex min-h-screen min-w-0 flex-1 flex-col">

          {/* HEADER */}
          <header className="flex h-16 shrink-0 items-center justify-between border-b border-white/[0.06] bg-[#070b1f]/60 px-5 backdrop-blur md:px-8">

            <div className="flex items-center gap-3 md:hidden">
              <button
                ref={mobileMenuButtonRef}
                type="button"
                aria-label="Open conversation navigation"
                aria-haspopup="dialog"
                aria-expanded={mobileDrawerOpen}
                aria-controls="mobile-chat-navigation"
                onClick={() => {
                  setProfileMenuOpen(false);
                  setMobileDrawerOpen(true);
                }}
                className="flex h-11 w-11 shrink-0 items-center justify-center rounded-xl text-slate-200 transition hover:bg-white/[0.06] focus-visible:outline-2 focus-visible:outline-violet-300"
              >
                <svg aria-hidden="true" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="2" strokeLinecap="round" className="h-5 w-5">
                  <path d="M4 6h16M4 12h16M4 18h16" />
                </svg>
              </button>
              <div className="flex h-8 w-8 items-center justify-center rounded-lg bg-gradient-to-br from-violet-600 to-indigo-600 text-xs font-semibold text-white">
                P
              </div>

              <span className="font-semibold text-white">
                Pranexa
              </span>
            </div>

            <div className="ml-auto flex items-center gap-3">

              <button
                type="button"
                className="rounded-lg px-3 py-2 text-sm text-slate-400 transition hover:bg-white/[0.06] hover:text-white focus-visible:outline-2 focus-visible:outline-violet-300"
              >
                Help
              </button>

              <div
                ref={profileMenuRef}
                className="relative"
                onClick={(event) => event.stopPropagation()}
              >
                <button
                  ref={profileButtonRef}
                  type="button"
                  aria-label={profileMenuOpen ? "Close account menu" : "Open account menu"}
                  aria-expanded={profileMenuOpen}
                  aria-controls="profile-account-menu"
                  onClick={() => {
                    if (signOutLoading) {
                      return;
                    }
                    setSignOutError(null);
                    setProfileMenuOpen((open) => !open);
                  }}
                  disabled={signOutLoading}
                  className="flex h-9 w-9 items-center justify-center rounded-full bg-gradient-to-br from-violet-500 to-indigo-600 text-xs font-semibold text-white ring-1 ring-white/15 transition hover:brightness-110 focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-violet-300 disabled:cursor-wait"
                >
                  PG
                </button>

                {profileMenuOpen && (
                  <div
                    id="profile-account-menu"
                    role="region"
                    aria-label="Account menu"
                    className="absolute right-0 z-20 mt-2 w-64 max-w-[calc(100vw-2.5rem)] rounded-xl border border-white/10 bg-[#0e1430] p-4 shadow-2xl shadow-black/50"
                  >
                    <p className="text-xs font-medium uppercase tracking-wide text-slate-500">
                      Signed in as
                    </p>
                    <p className="mt-1 break-all text-sm font-medium text-slate-100">
                      {session?.user.email || "Account information unavailable"}
                    </p>

                    {signOutError && (
                      <p role="alert" className="mt-3 text-sm text-rose-300">
                        {signOutError}
                      </p>
                    )}
                    {deleteAccountError && (
                      <p role="alert" className="mt-3 text-sm text-rose-300">
                        {deleteAccountError}
                      </p>
                    )}

                    <button
                      type="button"
                      onClick={() => void handleSignOut()}
                      disabled={signOutLoading}
                      className="mt-4 w-full rounded-lg px-3 py-2 text-left text-sm font-medium text-rose-300 transition hover:bg-rose-500/10 focus-visible:outline-2 focus-visible:outline-rose-300 disabled:cursor-wait disabled:opacity-60"
                    >
                      {signOutLoading ? "Signing out..." : "Sign out"}
                    </button>
                    <button
                      type="button"
                      onClick={() => void handleDeleteAccount()}
                      disabled={signOutLoading || deleteAccountLoading}
                      className="mt-2 w-full rounded-lg px-3 py-2 text-left text-sm font-medium text-rose-300 transition hover:bg-rose-500/10 focus-visible:outline-2 focus-visible:outline-rose-300 disabled:cursor-wait disabled:opacity-60"
                    >
                      {deleteAccountLoading ? "Deleting account..." : "Delete account"}
                    </button>
                  </div>
                )}
              </div>

            </div>
          </header>

          {/* CHAT */}
          <div className="flex min-h-0 flex-1 flex-col">

            {conversationLoadError ? (
              <div className="flex flex-1 items-center justify-center px-5 py-12">
                <div className="text-center">
                  <p role="alert" className="text-sm text-rose-300">
                    {conversationLoadError}
                  </p>
                  <button
                    type="button"
                    onClick={() => {
                      if (conversationId) {
                        void loadConversation(conversationId);
                      }
                    }}
                    disabled={!conversationId || conversationMessagesLoading || loading}
                    className="mt-4 rounded-xl bg-gradient-to-r from-violet-500 to-indigo-500 px-4 py-2 text-sm font-medium text-white transition hover:brightness-110 focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-violet-300 disabled:cursor-not-allowed disabled:opacity-50"
                  >
                    Retry
                  </button>
                </div>
              </div>
            ) : !hasMessages && !conversationMessagesLoading ? (

              /* EMPTY STATE */
              <div className="flex flex-1 items-center justify-center px-5 py-12">

                <div className="w-full max-w-3xl">

                  <div className="mb-8 text-center">

                    <div className="mx-auto mb-5 flex h-14 w-14 items-center justify-center rounded-2xl bg-gradient-to-br from-violet-600 to-indigo-600 text-xl font-semibold text-white shadow-xl shadow-violet-950/60 ring-1 ring-white/15">
                      P
                    </div>

                    <h1 className="text-3xl font-semibold tracking-tight text-white sm:text-4xl">
                      What do you want to understand?
                    </h1>

                    <p className="mx-auto mt-3 max-w-xl text-sm leading-6 text-slate-400 sm:text-base">
                      Ask Pranexa anything. Learn complex topics,
                      solve problems, understand documents, and
                      build your knowledge step by step.
                    </p>

                  </div>

                  <ChatComposer
                    message={message}
                    setMessage={setMessage}
                    loading={loading || conversationMessagesLoading || Boolean(conversationLoadError)}
                    mode={mode}
                    textareaRef={textareaRef}
                    onSubmit={handleSubmit}
                    onKeyDown={handleTextareaKeyDown}
                    onModeChange={selectMode}
                  />

                  {sendError && (
                    <p role="alert" className="mt-3 text-sm text-rose-300">
                      {sendError}
                    </p>
                  )}

                  <CapabilityCards
                    mode={mode}
                    onModeChange={selectMode}
                  />

                  <p className="mt-8 text-center text-xs text-slate-500">
                    Pranexa can make mistakes. Always verify important
                    information.
                  </p>

                </div>

              </div>

            ) : conversationMessagesLoading && messages.length === 0 ? (

              <div className="flex flex-1 items-center justify-center px-5 py-12">
                <div className="text-center">
                  <div className="mx-auto mb-3 flex h-10 w-10 animate-pulse items-center justify-center rounded-xl bg-gradient-to-br from-violet-600 to-indigo-600 text-sm font-semibold text-white">
                    P
                  </div>
                  <p className="text-sm text-slate-400">
                    Loading conversation...
                  </p>
                </div>
              </div>

            ) : (

              /* CONVERSATION */
              <>

                <div className="flex-1 overflow-y-auto px-5 py-8">

                  <div className="mx-auto w-full max-w-3xl space-y-8">

                    {messages.map((item) => (
                      <MessageBubble
                        key={item.id}
                        message={item}
                      />
                    ))}

                    {loading && (

                      <div className="flex items-start gap-3">

                        <div className="flex h-8 w-8 shrink-0 items-center justify-center rounded-xl bg-gradient-to-br from-violet-600 to-indigo-600 text-xs font-semibold text-white">
                          P
                        </div>

                        <div className="pt-1">

                          <div className="mb-1 text-sm font-medium text-white">
                            Pranexa
                          </div>

                          <div className="flex items-center gap-1 text-sm text-slate-400">
                            <span>Thinking</span>

                            <span className="animate-pulse">
                              •
                            </span>

                            <span
                              className="animate-pulse"
                              style={{
                                animationDelay: "150ms",
                              }}
                            >
                              •
                            </span>

                            <span
                              className="animate-pulse"
                              style={{
                                animationDelay: "300ms",
                              }}
                            >
                              •
                            </span>
                          </div>

                        </div>

                      </div>

                    )}

                    <div ref={messagesEndRef} />

                  </div>

                </div>

                {/* COMPOSER */}
                <div className="border-t border-white/[0.06] bg-[#070b1f]/80 px-5 py-4 backdrop-blur md:px-8">

                  <div className="mx-auto w-full max-w-3xl">

                    <ChatComposer
                      message={message}
                      setMessage={setMessage}
                      loading={loading || conversationMessagesLoading || Boolean(conversationLoadError)}
                      mode={mode}
                      textareaRef={textareaRef}
                      onSubmit={handleSubmit}
                      onKeyDown={handleTextareaKeyDown}
                      onModeChange={selectMode}
                    />

                    {sendError && (
                      <p role="alert" className="mt-3 text-sm text-rose-300">
                        {sendError}
                      </p>
                    )}

                    <p className="mt-3 text-center text-xs text-slate-500">
                      {modeLabels[mode]} · Pranexa can make mistakes.
                    </p>

                  </div>

                </div>

              </>

            )}

          </div>

        </section>

      </div>
    </main>
  );
}


type MobileChatDrawerProps = {
  conversations: Conversation[];
  conversationsLoading: boolean;
  conversationListError: string | null;
  conversationId: string | null;
  loading: boolean;
  email: string | undefined;
  signOutLoading: boolean;
  signOutError: string | null;
  deleteAccountLoading: boolean;
  deleteAccountError: string | null;
  onDeleteAccount: () => void;
  triggerRef: React.RefObject<HTMLButtonElement | null>;
  onClose: () => void;
  onRetry: () => void;
  onNewChat: () => void;
  onSelectConversation: (id: string) => void;
  onSignOut: () => void;
};

function MobileChatDrawer({
  conversations,
  conversationsLoading,
  conversationListError,
  conversationId,
  loading,
  email,
  signOutLoading,
  signOutError,
  deleteAccountLoading,
  deleteAccountError,
  onDeleteAccount,
  triggerRef,
  onClose,
  onRetry,
  onNewChat,
  onSelectConversation,
  onSignOut,
}: MobileChatDrawerProps) {
  const dialogRef = useRef<HTMLDialogElement>(null);
  const panelRef = useRef<HTMLDivElement>(null);

  useEffect(() => {
    const dialog = dialogRef.current;
    if (!dialog) return;

    const trigger = triggerRef.current;
    const body = document.body;
    const scrollY = window.scrollY;
    const previousStyle = {
      position: body.style.position,
      top: body.style.top,
      width: body.style.width,
      overflow: body.style.overflow,
    };
    body.style.position = "fixed";
    body.style.top = `-${scrollY}px`;
    body.style.width = "100%";
    body.style.overflow = "hidden";
    dialog.showModal();

    const animation = !window.matchMedia("(prefers-reduced-motion: reduce)").matches
      ? panelRef.current?.animate(
          [{ transform: "translateX(-100%)" }, { transform: "translateX(0)" }],
          { duration: 250, easing: "ease-out" }
        )
      : undefined;
    const desktop = window.matchMedia("(min-width: 768px)");
    const closeOnDesktop = () => {
      if (desktop.matches) onClose();
    };
    desktop.addEventListener("change", closeOnDesktop);
    closeOnDesktop();

    return () => {
      desktop.removeEventListener("change", closeOnDesktop);
      animation?.cancel();
      dialog.close();
      body.style.position = previousStyle.position;
      body.style.top = previousStyle.top;
      body.style.width = previousStyle.width;
      body.style.overflow = previousStyle.overflow;
      window.scrollTo(window.scrollX, scrollY);
      if (trigger?.isConnected && trigger.getClientRects().length) {
        trigger.focus({ preventScroll: true });
      }
    };
  }, [onClose, triggerRef]);

  return (
    <dialog
      ref={dialogRef}
      id="mobile-chat-navigation"
      aria-labelledby="mobile-chat-navigation-title"
      onCancel={(event) => {
        event.preventDefault();
        onClose();
      }}
      onKeyDown={(event) => {
        if (event.key === "Escape") {
          event.preventDefault();
          event.stopPropagation();
          onClose();
        }
      }}
      onClick={(event) => {
        if (event.target === event.currentTarget) onClose();
      }}
      className="fixed inset-0 m-0 h-[100dvh] max-h-none w-full max-w-none overflow-hidden border-0 bg-transparent p-0 text-slate-100 backdrop:bg-black/70 md:hidden"
    >
      <div
        ref={panelRef}
        className="flex h-full w-[min(20rem,calc(100vw-3rem))] flex-col overflow-y-auto overscroll-contain border-r border-white/10 bg-[#080d21] pb-[max(1rem,env(safe-area-inset-bottom))] pl-[max(1rem,env(safe-area-inset-left))] pr-4 pt-[max(1rem,env(safe-area-inset-top))] shadow-2xl shadow-black/50"
      >
        <div className="mb-6 flex items-center justify-between gap-3">
          <h2 id="mobile-chat-navigation-title" className="text-base font-semibold text-white">
            Pranexa
          </h2>
          <button
            type="button"
            onClick={onClose}
            aria-label="Close conversation navigation"
            className="flex h-11 w-11 items-center justify-center rounded-xl text-slate-300 transition hover:bg-white/[0.06] focus-visible:outline-2 focus-visible:outline-violet-300"
          >
            <svg aria-hidden="true" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="2" strokeLinecap="round" className="h-5 w-5">
              <path d="M6 6l12 12M18 6 6 18" />
            </svg>
          </button>
        </div>

        <button
          type="button"
          onClick={onNewChat}
          disabled={loading}
          className="flex min-h-11 w-full items-center gap-3 rounded-xl border border-violet-400/25 bg-violet-500/10 px-3 py-2 text-left text-sm font-medium text-violet-100 transition hover:bg-violet-500/20 focus-visible:outline-2 focus-visible:outline-violet-300 disabled:cursor-not-allowed disabled:opacity-40"
        >
          <span aria-hidden="true" className="text-lg">+</span>
          New chat
        </button>

        <h3 className="mt-7 px-3 text-xs font-medium uppercase tracking-wider text-slate-500">
          Recent conversations
        </h3>
        <nav aria-label="Recent conversations" className="mt-2 min-h-0 flex-1 space-y-1">
          {conversationsLoading ? (
            <p className="px-3 py-2 text-sm text-slate-400">Loading conversations...</p>
          ) : conversationListError ? (
            <div className="px-3 py-2">
              <p role="alert" className="text-sm text-rose-300">{conversationListError}</p>
              <button
                type="button"
                onClick={onRetry}
                className="mt-2 min-h-11 rounded-lg px-3 text-sm font-medium text-violet-200 transition hover:bg-white/[0.06] focus-visible:outline-2 focus-visible:outline-violet-300"
              >
                Retry
              </button>
            </div>
          ) : conversations.length === 0 ? (
            <p className="px-3 py-2 text-sm text-slate-400">No conversations yet</p>
          ) : (
            conversations.map((conversation) => (
              <button
                key={conversation.id}
                type="button"
                disabled={loading}
                aria-current={conversationId === conversation.id ? "true" : undefined}
                onClick={() => onSelectConversation(conversation.id)}
                className={`min-h-11 w-full rounded-xl px-3 py-2 text-left text-sm transition focus-visible:outline-2 focus-visible:outline-violet-300 ${
                  conversationId === conversation.id
                    ? "bg-violet-500/15 text-white ring-1 ring-violet-400/30"
                    : "text-slate-300 hover:bg-white/[0.05] hover:text-white"
                } disabled:cursor-not-allowed disabled:opacity-40`}
              >
                <span className="block truncate">{conversation.title || "Untitled conversation"}</span>
              </button>
            ))
          )}
        </nav>

        <div className="mt-5 border-t border-white/[0.06] px-3 pt-4">
          <p className="text-xs font-medium uppercase tracking-wide text-slate-500">Signed in as</p>
          <p className="mt-1 break-all text-sm text-slate-100">{email || "Account information unavailable"}</p>
          {signOutError && <p role="alert" className="mt-3 text-sm text-rose-300">{signOutError}</p>}
          {deleteAccountError && <p role="alert" className="mt-3 text-sm text-rose-300">{deleteAccountError}</p>}
          <button
            type="button"
            onClick={onSignOut}
            disabled={signOutLoading}
            className="mt-3 min-h-11 w-full rounded-lg px-3 text-left text-sm font-medium text-rose-300 transition hover:bg-rose-500/10 focus-visible:outline-2 focus-visible:outline-rose-300 disabled:cursor-wait disabled:opacity-60"
          >
            {signOutLoading ? "Signing out..." : "Sign out"}
          </button>
          <button
            type="button"
            onClick={onDeleteAccount}
            disabled={signOutLoading || deleteAccountLoading}
            className="mt-2 min-h-11 w-full rounded-lg px-3 text-left text-sm font-medium text-rose-300 transition hover:bg-rose-500/10 focus-visible:outline-2 focus-visible:outline-rose-300 disabled:cursor-wait disabled:opacity-60"
          >
            {deleteAccountLoading ? "Deleting account..." : "Delete account"}
          </button>
        </div>
      </div>
    </dialog>
  );
}


/* ============================================================
   CHAT COMPOSER
============================================================ */

type ChatComposerProps = {
  message: string;
  setMessage: (value: string) => void;
  loading: boolean;
  mode: ChatMode;
  textareaRef: React.RefObject<HTMLTextAreaElement | null>;
  onSubmit: (
    event?: React.FormEvent<HTMLFormElement>
  ) => void | Promise<void>;
  onKeyDown: (
    event: React.KeyboardEvent<HTMLTextAreaElement>
  ) => void;
  onModeChange: (mode: ChatMode) => void;
};

function ChatComposer({
  message,
  setMessage,
  loading,
  mode,
  textareaRef,
  onSubmit,
  onKeyDown,
  onModeChange,
}: ChatComposerProps) {
  return (
    <form
      onSubmit={(event) => {
        void onSubmit(event);
      }}
    >

      <div className="rounded-2xl border border-white/10 bg-[#0e1430]/80 p-2 shadow-xl shadow-black/30 backdrop-blur transition focus-within:border-violet-400/50 focus-within:shadow-violet-950/40 focus-within:ring-2 focus-within:ring-violet-500/20">

        <textarea
          ref={textareaRef}
          value={message}
          onChange={(event) => setMessage(event.target.value)}
          onKeyDown={onKeyDown}
          placeholder="Ask anything..."
          rows={3}
          disabled={loading}
          aria-label="Message Pranexa"
          className="w-full resize-none border-none bg-transparent px-4 py-3 text-[15px] leading-6 text-slate-100 outline-none placeholder:text-slate-500 disabled:cursor-not-allowed disabled:opacity-50"
        />

        <div className="flex items-center justify-between gap-2 px-2 pb-1">

          <div className="flex min-w-0 flex-wrap items-center gap-1.5">

            <button
              type="button"
              disabled={loading}
              className="rounded-lg px-3 py-2 text-xs text-slate-400 transition hover:bg-white/[0.06] hover:text-white focus-visible:outline-2 focus-visible:outline-violet-300 disabled:opacity-40"
            >
              + Attach
            </button>

            <div
              role="group"
              aria-label="Chat mode"
              className="flex items-center rounded-xl bg-black/30 p-0.5"
            >
              {(["explain", "learn", "solve"] as ChatMode[]).map((option) => {
                const active = mode === option;
                return (
                  <button
                    key={option}
                    type="button"
                    onClick={() => onModeChange(option)}
                    disabled={loading}
                    aria-pressed={active}
                    className={`rounded-lg px-3 py-1.5 text-xs font-medium capitalize transition focus-visible:outline-2 focus-visible:outline-violet-300 disabled:opacity-40 ${
                      active
                        ? modeStyles[option].active
                        : "text-slate-400 hover:text-white"
                    }`}
                  >
                    {option}
                  </button>
                );
              })}
            </div>

          </div>

          {/* SEND BUTTON */}
          <button
            type="submit"
            disabled={loading || !message.trim()}
            aria-label="Send message"
            title="Send message"
            className="flex h-10 w-10 shrink-0 cursor-pointer items-center justify-center rounded-xl bg-gradient-to-br from-violet-500 to-indigo-600 text-lg font-semibold text-white shadow-lg shadow-violet-950/50 transition hover:brightness-110 focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-violet-300 disabled:cursor-not-allowed disabled:opacity-30"
          >
            {loading ? "…" : "↑"}
          </button>

        </div>

      </div>

    </form>
  );
}


/* ============================================================
   MESSAGE BUBBLE
============================================================ */

type MessageBubbleProps = {
  message: Message;
};

function MessageBubble({
  message,
}: MessageBubbleProps) {
  const isUser = message.role === "user";

  return (
    <div
      className={`flex items-start gap-3 ${
        isUser
          ? "justify-end"
          : "justify-start"
      }`}
    >

      {!isUser && (
        <div className="flex h-8 w-8 shrink-0 items-center justify-center rounded-xl bg-gradient-to-br from-violet-600 to-indigo-600 text-xs font-semibold text-white ring-1 ring-white/10">
          P
        </div>
      )}

      <div
        className={`max-w-[90%] ${
          isUser
            ? "rounded-2xl rounded-tr-md bg-violet-200 px-4 py-3 text-slate-900 shadow-lg shadow-violet-950/30"
            : "min-w-0 rounded-2xl rounded-tl-md border border-white/[0.07] bg-slate-900/70 px-5 py-4 shadow-lg shadow-black/20 backdrop-blur"
        }`}
      >

        {!isUser && (
          <div className="mb-2 text-sm font-medium text-white">
            Pranexa
          </div>
        )}

        {isUser ? (

          <p className="whitespace-pre-wrap text-[15px] leading-6 text-slate-900">
            {message.content}
          </p>

        ) : (

          <div className="max-w-none text-slate-300">

            <ReactMarkdown
              remarkPlugins={[remarkGfm]}
              components={{

                h1: ({ children }) => (
                  <h1 className="mb-4 mt-6 text-2xl font-semibold tracking-tight text-white first:mt-0">
                    {children}
                  </h1>
                ),

                h2: ({ children }) => (
                  <h2 className="mb-3 mt-6 border-b border-white/[0.06] pb-2 text-xl font-semibold tracking-tight text-white first:mt-0">
                    {children}
                  </h2>
                ),

                h3: ({ children }) => (
                  <h3 className="mb-2 mt-5 text-lg font-semibold text-violet-200">
                    {children}
                  </h3>
                ),

                p: ({ children }) => (
                  <p className="mb-4 text-[15px] leading-7 text-slate-300">
                    {children}
                  </p>
                ),

                ul: ({ children }) => (
                  <ul className="mb-4 ml-5 list-disc space-y-1.5 text-[15px] leading-7 text-slate-300 marker:text-violet-400">
                    {children}
                  </ul>
                ),

                ol: ({ children }) => (
                  <ol className="mb-4 ml-5 list-decimal space-y-1.5 text-[15px] leading-7 text-slate-300 marker:text-violet-400">
                    {children}
                  </ol>
                ),

                li: ({ children }) => (
                  <li className="pl-1">
                    {children}
                  </li>
                ),

                strong: ({ children }) => (
                  <strong className="font-semibold text-white">
                    {children}
                  </strong>
                ),

                blockquote: ({ children }) => (
                  <blockquote className="my-4 rounded-r-lg border-l-4 border-violet-400/60 bg-violet-400/[0.06] py-2 pl-4 pr-3 italic text-slate-300">
                    {children}
                  </blockquote>
                ),

                hr: () => (
                  <hr className="my-6 border-white/10" />
                ),

                code: ({
                  className,
                  children,
                  ...props
                }) => {
                  const isBlock = Boolean(className);

                  if (!isBlock) {
                    return (
                      <code
                        className="rounded-md bg-violet-400/15 px-1.5 py-0.5 font-mono text-[0.9em] text-violet-100"
                        {...props}
                      >
                        {children}
                      </code>
                    );
                  }

                  return (
                    <code
                      className={`${className ?? ""} block overflow-x-auto font-mono text-[13px] leading-6`}
                      {...props}
                    >
                      {children}
                    </code>
                  );
                },

                pre: ({ children }) => (
                  <pre className="my-5 overflow-x-auto rounded-xl border border-white/10 bg-[#050816] p-4 text-slate-100 shadow-inner shadow-black/40">
                    {children}
                  </pre>
                ),

                a: ({ children, href }) => (
                  <a
                    href={href}
                    target="_blank"
                    rel="noopener noreferrer"
                    className="text-cyan-300 underline underline-offset-2 transition hover:text-cyan-200"
                  >
                    {children}
                  </a>
                ),

                table: ({ children }) => (
                  <div className="my-5 overflow-x-auto rounded-xl border border-white/10">
                    <table className="w-full border-collapse text-sm text-slate-300">
                      {children}
                    </table>
                  </div>
                ),

                th: ({ children }) => (
                  <th className="border-b border-white/10 bg-white/[0.05] px-3 py-2 text-left font-semibold text-white">
                    {children}
                  </th>
                ),

                td: ({ children }) => (
                  <td className="border-b border-white/[0.06] px-3 py-2">
                    {children}
                  </td>
                ),

              }}
            >
              {message.content}
            </ReactMarkdown>

          </div>

        )}

      </div>

    </div>
  );
}


/* ============================================================
   CAPABILITY CARDS
============================================================ */

type CapabilityCardsProps = {
  mode: ChatMode;
  onModeChange: (mode: ChatMode) => void;
};

function CapabilityCards({
  mode,
  onModeChange,
}: CapabilityCardsProps) {
  return (
    <div className="mt-8 grid grid-cols-1 gap-3 sm:grid-cols-3">

      {/* EXPLAIN */}
      <button
        type="button"
        onClick={() => onModeChange("explain")}
        className={`rounded-2xl border p-4 text-left backdrop-blur transition hover:-translate-y-0.5 focus-visible:outline-2 focus-visible:outline-violet-300 ${
          mode === "explain"
            ? modeStyles.explain.card
            : "border-white/[0.08] bg-white/[0.03] hover:border-white/20 hover:bg-white/[0.06]"
        }`}
      >

        <div className={`mb-3 flex h-8 w-8 items-center justify-center rounded-lg text-base ${modeStyles.explain.icon}`}>
          ✦
        </div>

        <div className="text-sm font-medium text-white">
          Explain
        </div>

        <div className="mt-1 text-xs leading-5 text-slate-400">
          Turn difficult concepts into clear explanations.
        </div>

      </button>


      {/* LEARN */}
      <button
        type="button"
        onClick={() => onModeChange("learn")}
        className={`rounded-2xl border p-4 text-left backdrop-blur transition hover:-translate-y-0.5 focus-visible:outline-2 focus-visible:outline-violet-300 ${
          mode === "learn"
            ? modeStyles.learn.card
            : "border-white/[0.08] bg-white/[0.03] hover:border-white/20 hover:bg-white/[0.06]"
        }`}
      >

        <div className={`mb-3 flex h-8 w-8 items-center justify-center rounded-lg text-base ${modeStyles.learn.icon}`}>
          ◇
        </div>

        <div className="text-sm font-medium text-white">
          Learn
        </div>

        <div className="mt-1 text-xs leading-5 text-slate-400">
          Learn step by step with an adaptive AI tutor.
        </div>

      </button>


      {/* SOLVE */}
      <button
        type="button"
        onClick={() => onModeChange("solve")}
        className={`rounded-2xl border p-4 text-left backdrop-blur transition hover:-translate-y-0.5 focus-visible:outline-2 focus-visible:outline-violet-300 ${
          mode === "solve"
            ? modeStyles.solve.card
            : "border-white/[0.08] bg-white/[0.03] hover:border-white/20 hover:bg-white/[0.06]"
        }`}
      >

        <div className={`mb-3 flex h-8 w-8 items-center justify-center rounded-lg text-base ${modeStyles.solve.icon}`}>
          ⌘
        </div>

        <div className="text-sm font-medium text-white">
          Solve
        </div>

        <div className="mt-1 text-xs leading-5 text-slate-400">
          Work through problems and understand the solution.
        </div>

      </button>

    </div>
  );
}