import os
import sys
import unittest

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

import render_nginx  # noqa: E402

KEY = "sk-kllm-teste-0123456789abcdef"


class TestRenderNginx(unittest.TestCase):
    def setUp(self):
        self.cfg = render_nginx.render(
            {
                "PORT": "8080",
                "KLLM_INTERNAL_PORT": "18080",
                "ROUTER_PORT": "18081",
                "KLLM_GATEWAY_KEY": KEY,
            }
        )

    def test_requires_auth_on_v1_and_mcp(self):
        self.assertIn("auth_request /__auth;", self.cfg)
        self.assertIn("~^[Bb]earer ", self.cfg)
        self.assertIn(KEY.replace("-", r"\-"), self.cfg)
        self.assertIn("location /v1/", self.cfg)
        self.assertIn("location /mcp", self.cfg)

    def test_rate_limit(self):
        self.assertIn("limit_req_zone", self.cfg)
        self.assertIn("limit_req zone=exaura_api", self.cfg)

    def test_does_not_rewrite_origin(self):
        self.assertNotIn("proxy_set_header Origin", self.cfg)
        self.assertNotIn("proxy_set_header Referer", self.cfg)

    def test_health_without_auth(self):
        self.assertIn("location = /health", self.cfg)
        health = self.cfg.split("location = /health", 1)[1].split("}", 1)[0]
        self.assertNotIn("auth_request", health)
        self.assertIn("18080/__relay/health", health)

    def test_mcp_strips_proxy_headers(self):
        mcp = self.cfg.split("location /mcp", 1)[1].split("\n    }", 1)[0]
        self.assertIn('proxy_set_header X-Forwarded-For "";', mcp)
        self.assertIn('proxy_set_header CF-Ray "";', mcp)
        self.assertIn('proxy_set_header Authorization "";', mcp)

    def test_ports(self):
        self.assertIn("listen 8080;", self.cfg)
        self.assertIn("127.0.0.1:18080", self.cfg)
        self.assertIn("127.0.0.1:18081", self.cfg)

    def test_rejects_short_key(self):
        with self.assertRaises(SystemExit):
            render_nginx.render(
                {
                    "PORT": "8080",
                    "KLLM_INTERNAL_PORT": "18080",
                    "ROUTER_PORT": "18081",
                    "KLLM_GATEWAY_KEY": "curta",
                }
            )

    def test_rejects_duplicate_ports(self):
        with self.assertRaises(SystemExit):
            render_nginx.render(
                {
                    "PORT": "8080",
                    "KLLM_INTERNAL_PORT": "8080",
                    "ROUTER_PORT": "18081",
                    "KLLM_GATEWAY_KEY": KEY,
                }
            )


if __name__ == "__main__":
    unittest.main()
