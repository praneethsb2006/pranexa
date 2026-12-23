import ipaddress
from typing import Literal, TypedDict
from urllib.parse import urlsplit


LOCAL_CORS_ORIGINS = (
    "http://localhost:3000",
    "http://127.0.0.1:3000",
    "http://192.168.56.1:3000",
)
LAN_DEVELOPMENT_HOST = "192.168.56.1"
AppEnvironment = Literal["development", "production"]


class CorsMiddlewareOptions(TypedDict):
    allow_origins: list[str]
    allow_credentials: bool
    allow_methods: list[str]
    allow_headers: list[str]


def parse_app_env(configured_env: str | None) -> AppEnvironment:
    if configured_env is None or not configured_env.strip():
        raise ValueError("APP_ENV must be set to development or production.")

    app_env = configured_env.strip().lower()
    if app_env == "development":
        return "development"
    if app_env == "production":
        return "production"

    raise ValueError("APP_ENV must be set to development or production.")


def _is_loopback_ip(hostname: str) -> bool:
    try:
        return ipaddress.ip_address(hostname).is_loopback
    except ValueError:
        return False


def parse_cors_origins(
    configured_origins: str | None,
    *,
    app_env: str | None,
) -> list[str]:
    environment = parse_app_env(app_env)

    if configured_origins is None or not configured_origins.strip():
        if environment == "production":
            raise ValueError("CORS_ORIGINS must be configured in production.")
        return list(LOCAL_CORS_ORIGINS)

    origins: list[str] = []
    seen_origins: set[str] = set()

    for raw_origin in configured_origins.split(","):
        origin = raw_origin.strip()
        if not origin:
            raise ValueError("CORS_ORIGINS must not contain empty origins.")
        if "*" in origin:
            raise ValueError("CORS_ORIGINS must not contain wildcard origins.")

        try:
            parsed_origin = urlsplit(origin)
            hostname = parsed_origin.hostname
            port = parsed_origin.port
        except ValueError as error:
            raise ValueError("CORS_ORIGINS contains an invalid origin.") from error

        if (
            parsed_origin.scheme.lower() not in {"http", "https"}
            or not hostname
            or any(character.isspace() for character in hostname)
            or parsed_origin.username is not None
            or parsed_origin.password is not None
            or parsed_origin.netloc.endswith(":")
            or parsed_origin.path not in {"", "/"}
            or "?" in origin
            or "#" in origin
        ):
            raise ValueError(
                "CORS_ORIGINS entries must be HTTP(S) origins without credentials, "
                "paths, queries, or fragments."
            )

        normalized_scheme = parsed_origin.scheme.lower()
        normalized_hostname = hostname.lower()
        is_local_name = (
            normalized_hostname == "localhost"
            or normalized_hostname.endswith(".localhost")
        )
        is_loopback = _is_loopback_ip(normalized_hostname)
        is_lan_development_host = (
            environment == "development"
            and normalized_hostname == LAN_DEVELOPMENT_HOST
        )

        if environment == "production" and normalized_scheme != "https":
            raise ValueError("CORS_ORIGINS must use HTTPS in production.")

        if normalized_scheme == "http" and not (
            is_local_name or is_loopback or is_lan_development_host
        ):
            raise ValueError(
                "CORS_ORIGINS must use HTTPS except for local development origins."
            )

        try:
            if ":" not in normalized_hostname:
                normalized_hostname = normalized_hostname.encode("idna").decode("ascii")
        except UnicodeError as error:
            raise ValueError("CORS_ORIGINS contains an invalid hostname.") from error

        if ":" in normalized_hostname:
            normalized_hostname = f"[{normalized_hostname.strip('[]')}]"

        if port == (443 if normalized_scheme == "https" else 80):
            port = None

        normalized_origin = f"{normalized_scheme}://{normalized_hostname}"
        if port is not None:
            normalized_origin = f"{normalized_origin}:{port}"

        if normalized_origin not in seen_origins:
            origins.append(normalized_origin)
            seen_origins.add(normalized_origin)

    return origins


def get_cors_middleware_options(
    *,
    app_env: str | None,
    configured_origins: str | None,
) -> CorsMiddlewareOptions:
    return {
        "allow_origins": parse_cors_origins(
            configured_origins,
            app_env=app_env,
        ),
        "allow_credentials": False,
        "allow_methods": ["GET", "POST"],
        "allow_headers": ["Authorization", "Content-Type", "Accept"],
    }
