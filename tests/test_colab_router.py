import os
import sys
import unittest

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

import colab_router as cr  # noqa: E402


def public_resolver(host, port, **kwargs):
    return [(2, 1, 6, "", ("93.184.216.34", 443))]


def private_resolver(host, port, **kwargs):
    return [(2, 1, 6, "", ("127.0.0.1", 443))]


class TestHostAllowed(unittest.TestCase):
    def test_exact_host(self):
        self.assertTrue(cr.host_allowed("trycloudflare.com", ["trycloudflare.com"]))

    def test_subdomain(self):
        self.assertTrue(cr.host_allowed("abc.trycloudflare.com", ["trycloudflare.com"]))

    def test_suffix_confusion(self):
        self.assertFalse(cr.host_allowed("trycloudflare.com.evil.com", ["trycloudflare.com"]))
        self.assertFalse(cr.host_allowed("evil-trycloudflare.com", ["trycloudflare.com"]))

    def test_empty_allowlist(self):
        self.assertFalse(cr.host_allowed("abc.trycloudflare.com", []))


class TestValidateColabUrl(unittest.TestCase):
    def test_accepts_allowed_https(self):
        url = cr.validate_colab_url(
            "https://abc.trycloudflare.com/",
            ["trycloudflare.com"],
            resolver=public_resolver,
        )
        self.assertEqual(url, "https://abc.trycloudflare.com")

    def test_keeps_path(self):
        url = cr.validate_colab_url(
            "https://abc.trycloudflare.com/api/",
            ["trycloudflare.com"],
            resolver=public_resolver,
        )
        self.assertEqual(url, "https://abc.trycloudflare.com/api")

    def test_rejects_http(self):
        with self.assertRaises(ValueError):
            cr.validate_colab_url(
                "http://abc.trycloudflare.com",
                ["trycloudflare.com"],
                resolver=public_resolver,
            )

    def test_rejects_userinfo(self):
        with self.assertRaises(ValueError):
            cr.validate_colab_url(
                "https://user:pass@abc.trycloudflare.com",
                ["trycloudflare.com"],
                resolver=public_resolver,
            )

    def test_rejects_non_443_port(self):
        with self.assertRaises(ValueError):
            cr.validate_colab_url(
                "https://abc.trycloudflare.com:8443",
                ["trycloudflare.com"],
                resolver=public_resolver,
            )

    def test_rejects_ip_literal(self):
        with self.assertRaises(ValueError):
            cr.validate_colab_url(
                "https://127.0.0.1",
                ["127.0.0.1"],
                resolver=public_resolver,
            )

    def test_rejects_host_outside_allowlist(self):
        with self.assertRaises(ValueError):
            cr.validate_colab_url(
                "https://evil.com",
                ["trycloudflare.com"],
                resolver=public_resolver,
            )

    def test_rejects_private_resolution(self):
        with self.assertRaises(ValueError):
            cr.validate_colab_url(
                "https://abc.trycloudflare.com",
                ["trycloudflare.com"],
                resolver=private_resolver,
            )


if __name__ == "__main__":
    unittest.main()
