import unittest

from fastapi import FastAPI
from fastapi.testclient import TestClient
from starlette.middleware.cors import CORSMiddleware

from app.config import (
    LOCAL_CORS_ORIGINS,
    get_cors_middleware_options,
    parse_app_env,
    parse_cors_origins,
)


class CorsOriginConfigTests(unittest.TestCase):
    def test_development_defaults_to_existing_local_origins(self):
        self.assertEqual(
            parse_cors_origins(None, app_env="development"),
            list(LOCAL_CORS_ORIGINS),
        )
        self.assertEqual(
            parse_cors_origins("  ", app_env="development"),
            list(LOCAL_CORS_ORIGINS),
        )

    def test_app_env_requires_a_supported_value(self):
        for configured_env in (None, "", " ", "test", "staging"):
            with self.subTest(configured_env=configured_env):
                with self.assertRaisesRegex(ValueError, "APP_ENV"):
                    parse_app_env(configured_env)

        self.assertEqual(parse_app_env(" DEVELOPMENT "), "development")
        self.assertEqual(parse_app_env("production"), "production")

    def test_production_requires_configured_origins(self):
        for configured_origins in (None, "", "  "):
            with self.subTest(configured_origins=configured_origins):
                with self.assertRaisesRegex(ValueError, "CORS_ORIGINS"):
                    parse_cors_origins(
                        configured_origins,
                        app_env="production",
                    )

    def test_production_accepts_https_and_rejects_http_origins(self):
        self.assertEqual(
            parse_cors_origins(
                "https://Pranexa.example:443/",
                app_env="production",
            ),
            ["https://pranexa.example"],
        )

        for origin in (
            "http://frontend.example",
            "http://localhost:3000",
            "http://127.0.0.1:3000",
            "http://[::1]:3000",
        ):
            with self.subTest(origin=origin):
                with self.assertRaisesRegex(ValueError, "HTTPS"):
                    parse_cors_origins(origin, app_env="production")

    def test_comma_separated_origins_are_trimmed_normalized_and_deduplicated(self):
        self.assertEqual(
            parse_cors_origins(
                " https://Pranexa.example:443/, http://localhost:3000, "
                "https://pranexa.example ",
                app_env="development",
            ),
            ["https://pranexa.example", "http://localhost:3000"],
        )

    def test_development_accepts_valid_ipv4_and_ipv6_loopback_origins(self):
        self.assertEqual(
            parse_cors_origins(
                "http://127.0.0.1:3000,http://127.42.0.7:3000,"
                "http://[::1]:3000",
                app_env="development",
            ),
            [
                "http://127.0.0.1:3000",
                "http://127.42.0.7:3000",
                "http://[::1]:3000",
            ],
        )

    def test_development_rejects_invalid_or_deceptive_127_hosts(self):
        for origin in (
            "http://127.0.0.999:3000",
            "http://127.example.test:3000",
        ):
            with self.subTest(origin=origin):
                with self.assertRaisesRegex(ValueError, "HTTPS"):
                    parse_cors_origins(origin, app_env="development")

    def test_lan_origin_is_a_development_only_exception(self):
        self.assertEqual(
            parse_cors_origins(
                "http://192.168.56.1:3000",
                app_env="development",
            ),
            ["http://192.168.56.1:3000"],
        )

        with self.assertRaisesRegex(ValueError, "HTTPS"):
            parse_cors_origins(
                "http://192.168.56.2:3000",
                app_env="development",
            )

        with self.assertRaisesRegex(ValueError, "HTTPS"):
            parse_cors_origins(
                "http://192.168.56.1:3000",
                app_env="production",
            )

    def test_wildcard_origin_is_rejected(self):
        with self.assertRaisesRegex(ValueError, "wildcard"):
            parse_cors_origins("*", app_env="development")

    def test_malformed_or_non_origin_values_are_rejected(self):
        for invalid_origins in (
            "https://frontend.example/path",
            "https://frontend.example?query=1",
            "https://user:password@frontend.example",
            "https://@frontend.example",
            "ftp://frontend.example",
            "https://frontend.example,",
            "https://frontend.example:",
            "https://frontend.example#",
            "https://frontend.example:invalid",
            "http://frontend.example",
        ):
            with self.subTest(invalid_origins=invalid_origins):
                with self.assertRaises(ValueError):
                    parse_cors_origins(
                        invalid_origins,
                        app_env="development",
                    )


class CorsMiddlewareTests(unittest.TestCase):
    def setUp(self):
        app = FastAPI()
        app.add_middleware(
            CORSMiddleware,
            **get_cors_middleware_options(
                app_env="development",
                configured_origins="http://localhost:3000",
            ),
        )

        @app.get("/resource")
        async def get_resource():
            return {"ok": True}

        @app.post("/resource")
        async def post_resource():
            return {"ok": True}

        self.client = TestClient(app)
        self.addCleanup(self.client.close)

    def test_allowed_origin_actual_response(self):
        response = self.client.get(
            "/resource",
            headers={"Origin": "http://localhost:3000"},
        )

        self.assertEqual(response.status_code, 200)
        self.assertEqual(
            response.headers["access-control-allow-origin"],
            "http://localhost:3000",
        )
        self.assertNotIn("access-control-allow-credentials", response.headers)

    def test_preflight_allows_frontend_method_and_headers(self):
        response = self.client.options(
            "/resource",
            headers={
                "Origin": "http://localhost:3000",
                "Access-Control-Request-Method": "POST",
                "Access-Control-Request-Headers": (
                    "authorization,content-type,accept"
                ),
            },
        )

        self.assertEqual(response.status_code, 200)
        self.assertEqual(
            response.headers["access-control-allow-origin"],
            "http://localhost:3000",
        )
        self.assertIn("GET", response.headers["access-control-allow-methods"])
        self.assertIn("POST", response.headers["access-control-allow-methods"])
        self.assertIn(
            "authorization",
            response.headers["access-control-allow-headers"].lower(),
        )
        self.assertIn(
            "content-type",
            response.headers["access-control-allow-headers"].lower(),
        )
        self.assertIn(
            "accept",
            response.headers["access-control-allow-headers"].lower(),
        )
        self.assertNotIn("access-control-allow-credentials", response.headers)

    def test_preflight_rejects_disallowed_origin_method_and_header(self):
        disallowed_origin = self.client.options(
            "/resource",
            headers={
                "Origin": "https://attacker.example",
                "Access-Control-Request-Method": "POST",
            },
        )
        self.assertEqual(disallowed_origin.status_code, 400)
        self.assertNotIn("access-control-allow-origin", disallowed_origin.headers)

        disallowed_method = self.client.options(
            "/resource",
            headers={
                "Origin": "http://localhost:3000",
                "Access-Control-Request-Method": "DELETE",
            },
        )
        self.assertEqual(disallowed_method.status_code, 400)

        disallowed_header = self.client.options(
            "/resource",
            headers={
                "Origin": "http://localhost:3000",
                "Access-Control-Request-Method": "POST",
                "Access-Control-Request-Headers": "x-unapproved",
            },
        )
        self.assertEqual(disallowed_header.status_code, 400)

    def test_disallowed_origin_actual_response_has_no_cors_permission(self):
        response = self.client.get(
            "/resource",
            headers={"Origin": "https://attacker.example"},
        )

        self.assertEqual(response.status_code, 200)
        self.assertNotIn("access-control-allow-origin", response.headers)


if __name__ == "__main__":
    unittest.main()
