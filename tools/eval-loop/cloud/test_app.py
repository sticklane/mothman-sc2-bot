import copy
import time
import unittest
from unittest.mock import patch

import app
from objects import Conflict


class AccessTests(unittest.TestCase):
    def setUp(self):
        self.client = app.app.test_client()
        self.data = []
        self.library = {
            "clips": [
                {
                    "key": "demo",
                    "name": "clip",
                    "race": "Protoss",
                    "enemy": "Zerg",
                    "sha": "digest",
                    "fronts": [],
                }
            ],
            "ready": {"demo": {"first": 20, "last": 40, "step": 2}},
            "views": {},
            "files": {},
            "scenarios": {},
        }
        self.claims = {
            "sub": "one",
            "exp": time.time() + 300,
            "email_verified": True,
            "email": "a@example.com",
            "nonce": "test",
        }
        for target, kw in [
            (
                app,
                {
                    "api": lambda: None,
                    "library": lambda: self.library,
                    "policy": lambda: ("web-id", {"a@example.com"}),
                    "read": lambda *_: (copy.deepcopy(self.data), "2"),
                    "put": self.save,
                },
            ),
            (app.id_token, {"verify_oauth2_token": self.verify}),
        ]:
            scope = patch.multiple(target, **kw)
            scope.start()
            self.addCleanup(scope.stop)
        self.note = {
            "clip": "demo",
            "loop": 24,
            "text": "Move to the mineral line",
            "request_id": "a" * 36,
        }
        self.headers = {"Origin": app.ORIGIN}

    def verify(self, token, request, audience):
        self.assertEqual(audience, "web-id")
        if token != "good":
            raise ValueError
        return self.claims

    def save(self, session, bucket, name, gen, data):
        self.assertEqual(gen, "2")
        self.data = data

    def sign(self):
        self.client.set_cookie(app.COOKIE, "good")

    def test_private_routes_and_no_media_url_bypass(self):
        self.assertEqual(self.client.get("/health").data, b"ok")
        landing = self.client.get("/")
        self.assertIn(b"accounts.google.com/gsi/client", landing.data)
        self.assertNotIn(b"Queue feedback", landing.data)
        for path in [
            "/index",
            "/state",
            "/comments.json",
            "/media/demo.jpg",
            "/media/demo.mp4",
            "/media/demo.SC2Replay",
        ]:
            self.assertEqual(self.client.get(path).status_code, 401)
        self.sign()
        self.assertEqual(self.client.get("/media/other.mp4").status_code, 404)
        self.assertIn(b"Queue feedback", self.client.get("/").data)
        self.claims["email"] = "outsider@example.com"
        self.assertEqual(self.client.get("/index").status_code, 401)
        self.claims.update(email="a@example.com", email_verified=False)
        self.assertEqual(self.client.get("/state").status_code, 401)

    def test_revocation_and_expiration_apply_to_every_request(self):
        self.sign()
        self.assertEqual(self.client.get("/index").status_code, 200)
        with patch.object(app, "policy", return_value=("web-id", {"other@example.com"})):
            self.assertEqual(self.client.get("/state").status_code, 401)
            self.assertEqual(self.client.get("/media/demo.mp4").status_code, 401)
        self.claims["exp"] = time.time() - 1
        self.assertEqual(self.client.get("/comments.json").status_code, 401)

    def test_login_challenge_and_logout(self):
        login = lambda: self.client.post(
            "/login", headers=self.headers, json={"credential": "good"}
        )
        self.assertEqual(login().status_code, 403)
        self.client.set_cookie(app.NONCE, "test")
        response = login()
        self.assertEqual(response.status_code, 204)
        for flag in ("Secure", "HttpOnly", "SameSite=Lax"):
            self.assertIn(flag, response.headers["Set-Cookie"])
        self.assertEqual(self.client.get("/index").status_code, 200)
        self.assertEqual(
            self.client.post("/logout", headers=self.headers, json={}).status_code, 204
        )
        self.assertEqual(self.client.get("/index").status_code, 401)

    def test_ownership_stale_clock_retry_and_csrf(self):
        self.sign()
        self.assertEqual(self.client.post("/comment", json=self.note).status_code, 403)
        for invalid in (
            {"clip": "fake"},
            {"loop": 25},
            {"loop": False},
            {"front": 1},
            {"scenario": "unknown"},
        ):
            self.assertEqual(
                self.client.post(
                    "/comment", headers=self.headers, json=self.note | invalid
                ).status_code,
                400,
            )

        def race(*args):
            if not self.data:
                self.data = [dict(args[-1][0], request_id="b" * 36, owner="other")]
                raise Conflict
            self.save(*args)

        with patch.object(app, "put", race):
            self.assertEqual(
                self.client.post(
                    "/comment", headers=self.headers, json=self.note
                ).status_code,
                200,
            )
        notes = self.client.post("/comment", headers=self.headers, json=self.note).json
        self.assertEqual(len(notes), 2)
        self.assertNotIn("owner", notes[0])
        self.assertTrue(notes[0]["mine"])
        change = {"status": "withdraw", "id": 1}
        self.assertEqual(
            self.client.post("/status", headers=self.headers, json=change).status_code,
            403,
        )
        change["id"] = 2
        self.assertEqual(
            self.client.post("/status", headers=self.headers, json=change).json[0][
                "resolution"
            ],
            "Withdrawn",
        )
        self.assertEqual(
            self.client.post(
                "/status", headers=self.headers, json=change | {"status": "reopen"}
            ).json[0]["version"],
            3,
        )


if __name__ == "__main__":
    unittest.main()
