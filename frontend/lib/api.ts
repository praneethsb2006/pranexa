import { supabase } from "@/lib/supabase";

const LOCAL_API_BASE_URL = "http://localhost:8000";

export class ApiConfigurationError extends Error {
  constructor(message: string) {
    super(message);
    this.name = "ApiConfigurationError";
  }
}

export function getApiUrl(path: string): string {
  const configuredBaseUrl = process.env.NEXT_PUBLIC_API_BASE_URL?.trim();
  const isProduction = process.env.NODE_ENV === "production";

  if (!configuredBaseUrl && isProduction) {
    throw new ApiConfigurationError(
      "NEXT_PUBLIC_API_BASE_URL must be configured with the deployed HTTPS API URL."
    );
  }

  if (!path.startsWith("/") || path.startsWith("//")) {
    throw new ApiConfigurationError("The API request path is invalid.");
  }

  const baseUrl = configuredBaseUrl || LOCAL_API_BASE_URL;
  let parsedBaseUrl: URL;

  try {
    parsedBaseUrl = new URL(baseUrl);
  } catch {
    throw new ApiConfigurationError(
      "NEXT_PUBLIC_API_BASE_URL must be a valid HTTP or HTTPS URL."
    );
  }

  const authority = baseUrl.match(/^[a-z][a-z\d+.-]*:\/\/([^/?#]*)/i)?.[1];
  if (
    !["http:", "https:"].includes(parsedBaseUrl.protocol) ||
    !authority ||
    authority.includes("@") ||
    parsedBaseUrl.username ||
    parsedBaseUrl.password ||
    parsedBaseUrl.search ||
    parsedBaseUrl.hash ||
    baseUrl.includes("?") ||
    baseUrl.includes("#")
  ) {
    throw new ApiConfigurationError(
      "NEXT_PUBLIC_API_BASE_URL must be an HTTP or HTTPS URL without credentials, query parameters, or a fragment."
    );
  }

  if (
    isProduction &&
    (parsedBaseUrl.protocol !== "https:" ||
      parsedBaseUrl.hostname === "localhost" ||
      parsedBaseUrl.hostname.endsWith(".localhost") ||
      parsedBaseUrl.hostname.startsWith("127.") ||
      parsedBaseUrl.hostname === "[::1]")
  ) {
    throw new ApiConfigurationError(
      "NEXT_PUBLIC_API_BASE_URL must use a deployed HTTPS host in production."
    );
  }

  const normalizedBaseUrl = parsedBaseUrl.toString().replace(/\/+$/, "");
  return new URL(path.slice(1), `${normalizedBaseUrl}/`).toString();
}

function isJsonBody(body: BodyInit | null | undefined): body is string {
  if (typeof body !== "string") {
    return false;
  }

  try {
    JSON.parse(body);
    return true;
  } catch {
    return false;
  }
}

export async function authenticatedFetch(
  input: RequestInfo | URL,
  init: RequestInit = {}
): Promise<Response> {
  const {
    data: { session },
    error,
  } = await supabase.auth.getSession();

  if (error) {
    throw new Error("Unable to retrieve the authentication session.");
  }

  if (!session?.access_token) {
    throw new Error("Authentication required. Please sign in and try again.");
  }

  const headers = new Headers(init.headers);
  headers.set("Authorization", `Bearer ${session.access_token}`);

  if (!headers.has("Content-Type") && isJsonBody(init.body)) {
    headers.set("Content-Type", "application/json");
  }

  return fetch(input, {
    ...init,
    headers,
  });
}
