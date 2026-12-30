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
        self.elo = {
            "at": "2026-12-29T03:23:44Z",
            "target": 1700,
            "bots": [{"name": "Mothman-P", "elo": 1620, "updated": "2026-12-28T00:00:00Z", "engine": "rust"}],
            "rolling": {"Mothman-P": {"count": 25, "scores": {"25": 1610}}},
            "rolling_matchups": {
                "windows": [15, 25, 50],
                "bot_windows": [15, 25],
                "cohorts": {"rust": {"PvZ": {"count": 25, "scores": {"15": 1627, "25": 1631, "all": 1525}}}},
                "by_bot": {"Mothman-P": {"Z": {"count": 15, "scores": {"15": 1620}}}},
            },
        }
        self.mem_state = {
            "schema": "mothman-state/v1",
            "rebuilt_at": "2026-12-29T06:10:00Z",
            "live_production": {"wave_id": "W07-v2.7c", "controls_untouched": True},
            "sealed_budgets": {"hsc28_virgin_2026": {"initial": 124, "spent": 115, "remaining": 9}},
        }
        for target, kw in [
            (
                app,
                {
                    "api": lambda: None,
                    "library": lambda: self.library,
                    "elo_snapshot": lambda: copy.deepcopy(self.elo),
                    "state_snapshot": lambda: copy.deepcopy(self.mem_state),
                    "policy": lambda: ("web-id", {"a@example.com"}),
                    "read": lambda *_: (copy.deepcopy(self.data), "2"),
                    "put": self.save,
                },
            ),
            (
                app.id_token,
                {
                    "verify_oauth2_token": self.verify,
                    "verify_token": self.verify_iap,
                },
            ),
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
        self.iap_claims = {
            "iss": app.IAP_ISSUER,
            "aud": app.IAP_AUDIENCE,
            "sub": "accounts.google.com:iap-one",
            "exp": time.time() + 300,
            "email": "a@example.com",
        }
        self.headers = {"Origin": app.ORIGIN}

    def verify(self, token, request, audience):
        self.assertEqual(audience, "web-id")
        if token != "good":
            raise ValueError
        return self.claims

    def verify_iap(self, token, request, audience=None, certs_url=None):
        self.assertEqual(audience, app.IAP_AUDIENCE)
        self.assertEqual(certs_url, app.IAP_CERTS_URL)
        if token != "good-iap":
            raise ValueError
        return self.iap_claims

    def save(self, session, bucket, name, gen, data):
        self.assertEqual(gen, "2")
        self.data = data

    def sign(self):
        self.client.set_cookie(app.COOKIE, "good")

    def test_private_routes_and_no_media_url_bypass(self):
        self.assertEqual(self.client.get("/health").data, b"ok")
        landing = self.client.get("/")
        self.assertIn(b"accounts.google.com/gsi/client", landing.data)
        self.assertNotIn(b"Save for review", landing.data)
        atlas_landing = self.client.get("/atlas")
        self.assertEqual(atlas_landing.status_code, 200)
        self.assertIn(b"accounts.google.com/gsi/client", atlas_landing.data)
        self.assertNotIn(b"Wave &amp; Decision Memory", atlas_landing.data)
        for path in [
            "/index",
            "/state",
            "/comments.json",
            "/elo.json",
            "/state.json",
            "/media/demo.jpg",
            "/media/demo.mp4",
            "/media/demo.SC2Replay",
        ]:
            self.assertEqual(self.client.get(path).status_code, 401)
        self.sign()
        self.assertEqual(self.client.get("/media/other.mp4").status_code, 404)
        home = self.client.get("/")
        self.assertIn(b"Save for review", home.data)
        self.assertIn(b'href="/atlas"', home.data)
        self.claims["email"] = "outsider@example.com"
        self.assertEqual(self.client.get("/index").status_code, 401)
        outsider_atlas = self.client.get("/atlas")
        self.assertIn(b"accounts.google.com/gsi/client", outsider_atlas.data)
        self.assertNotIn(b"Wave &amp; Decision Memory", outsider_atlas.data)
        self.assertEqual(self.client.get("/elo.json").status_code, 401)
        self.assertEqual(self.client.get("/state.json").status_code, 401)
        self.claims.update(email="a@example.com", email_verified=False)
        self.assertEqual(self.client.get("/state").status_code, 401)
        unverified_atlas = self.client.get("/atlas")
        self.assertIn(b"accounts.google.com/gsi/client", unverified_atlas.data)
        self.assertNotIn(b"Wave &amp; Decision Memory", unverified_atlas.data)
        self.assertEqual(self.client.get("/elo.json").status_code, 401)
        self.assertEqual(self.client.get("/state.json").status_code, 401)

    def test_atlas_and_elo_auth_strict_csp_and_zero_external_cdns(self):
        import re

        unauth_atlas = self.client.get("/atlas")
        self.assertEqual(unauth_atlas.status_code, 200)
        self.assertIn(b"accounts.google.com/gsi/client", unauth_atlas.data)
        self.assertNotIn(b"Wave &amp; Decision Memory", unauth_atlas.data)
        self.assertEqual(self.client.get("/elo.json").status_code, 401)
        self.assertEqual(self.client.get("/state.json").status_code, 401)
        self.sign()
        res = self.client.get("/atlas")
        self.assertEqual(res.status_code, 200)
        csp = res.headers["Content-Security-Policy"]
        self.assertIn("default-src 'self'", csp)
        m = re.search(r"script-src 'nonce-([^']+)'", csp)
        self.assertIsNotNone(m)
        nonce = m.group(1)
        body = res.data.decode("utf-8")
        self.assertIn(f'<script nonce="{nonce}">', body)
        self.assertNotIn("@NONCE@", body)
        self.assertNotIn("https://", body)
        self.assertNotIn("http://", body)
        self.assertIn('href="/"', body)
        self.assertIn("Wave &amp; Decision Memory", body)
        self.assertIn("'/state.json'", body)

        elo_res = self.client.get("/elo.json")
        self.assertEqual(elo_res.status_code, 200)
        self.assertEqual(elo_res.json["rolling_matchups"]["cohorts"]["rust"]["PvZ"]["scores"]["25"], 1631)

        st_res = self.client.get("/state.json")
        self.assertEqual(st_res.status_code, 200)
        self.assertEqual(st_res.json["live_production"]["wave_id"], "W07-v2.7c")
        self.assertEqual(st_res.json["sealed_budgets"]["hsc28_virgin_2026"]["remaining"], 9)

        with patch.object(app, "elo_snapshot", return_value={}):
            empty_res = self.client.get("/elo.json")
            self.assertEqual(empty_res.status_code, 200)
            self.assertEqual(empty_res.json, {})

        with patch.object(app, "state_snapshot", return_value={}):
            empty_st = self.client.get("/state.json")
            self.assertEqual(empty_st.status_code, 200)
            self.assertEqual(empty_st.json, {})

        with patch.object(app, "policy", return_value=("web-id", {"other@example.com"})):
            denied_atlas = self.client.get("/atlas")
            self.assertIn(b"accounts.google.com/gsi/client", denied_atlas.data)
            self.assertNotIn(b"Wave &amp; Decision Memory", denied_atlas.data)
            self.assertEqual(self.client.get("/elo.json").status_code, 401)
            self.assertEqual(self.client.get("/state.json").status_code, 401)

    def test_iap_jwt_auth_and_both_cloud_run_origins(self):
        iap_headers = {app.IAP_HEADER: "good-iap"}
        self.assertEqual(self.client.get("/atlas", headers=iap_headers).status_code, 200)
        self.assertEqual(self.client.get("/elo.json", headers=iap_headers).status_code, 200)
        self.assertEqual(self.client.get("/state.json", headers=iap_headers).status_code, 200)
        home = self.client.get("/", headers=iap_headers)
        self.assertEqual(home.status_code, 200)
        self.assertIn(b"Save for review", home.data)
        bad_iap_atlas = self.client.get("/atlas", headers={app.IAP_HEADER: "bad-iap"})
        self.assertEqual(bad_iap_atlas.status_code, 200)
        self.assertIn(b"accounts.google.com/gsi/client", bad_iap_atlas.data)
        self.assertNotIn(b"Wave &amp; Decision Memory", bad_iap_atlas.data)
        self.assertEqual(
            self.client.get("/elo.json", headers={app.IAP_HEADER: "bad-iap"}).status_code,
            401,
        )
        alt_origin = "https://mothman-film-uc2et4bdta-uc.a.run.app"
        res = self.client.post(
            "/comment",
            headers=iap_headers | {"Origin": alt_origin},
            json=self.note,
        )
        self.assertEqual(res.status_code, 200)
        self.assertEqual(len(res.json), 1)
        self.assertTrue(res.json[0]["mine"])
        self.iap_claims["email"] = "outsider@example.com"
        self.assertNotIn(
            b"Wave &amp; Decision Memory",
            self.client.get("/atlas", headers=iap_headers).data,
        )
        self.assertEqual(self.client.get("/elo.json", headers=iap_headers).status_code, 401)
        self.iap_claims["email"] = "a@example.com"
        self.iap_claims["iss"] = "https://evil.example"
        self.assertNotIn(
            b"Wave &amp; Decision Memory",
            self.client.get("/atlas", headers=iap_headers).data,
        )
        self.assertEqual(self.client.get("/elo.json", headers=iap_headers).status_code, 401)
        self.iap_claims["iss"] = app.IAP_ISSUER
        self.iap_claims["exp"] = time.time() - 5
        self.assertNotIn(
            b"Wave &amp; Decision Memory",
            self.client.get("/atlas", headers=iap_headers).data,
        )
        self.assertEqual(self.client.get("/elo.json", headers=iap_headers).status_code, 401)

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

    def test_only_active_clip_notes_exposed_and_monotonic_id_after_wave_reset(self):
        self.sign()
        self.data = [
            {
                "id": 10,
                "clip": "demo",
                "name": "clip",
                "body": "active clip note",
                "loop": 24,
                "owner": "one",
                "request_id": "d" * 36,
                "resolution": None,
                "report": None,
                "version": 1,
            },
            {
                "id": 11,
                "clip": "retired-v26",
                "name": "old-clip",
                "body": "retired wave note",
                "loop": 24,
                "owner": "one",
                "request_id": "e" * 36,
                "resolution": None,
                "report": None,
                "version": 1,
            },
        ]
        state_res = self.client.get("/state")
        self.assertEqual(state_res.status_code, 200)
        self.assertEqual([n["id"] for n in state_res.json["notes"]], [10])
        comments_res = self.client.get("/comments.json")
        self.assertEqual(comments_res.status_code, 200)
        self.assertEqual([n["id"] for n in comments_res.json], [10])
        # Withdrawing a retired-wave note is rejected.
        self.assertEqual(
            self.client.post(
                "/status",
                headers=self.headers,
                json={"status": "withdraw", "id": 11},
            ).status_code,
            403,
        )

        # After wave reset clears notes.json, new note IDs stay strictly above watermarks.
        self.data = []
        self.library["min_note_id"] = 42

        def read_with_meta(_session, _bucket, name, default=None):
            if name == "notes_meta.json":
                return ({"min_note_id": 55}, "1")
            return (copy.deepcopy(self.data), "2")

        with patch.object(app, "read", side_effect=read_with_meta):
            posted = self.client.post(
                "/comment", headers=self.headers, json=self.note
            )
        self.assertEqual(posted.status_code, 200)
        self.assertEqual([n["id"] for n in posted.json], [56])

    def test_film_allowed_emails_env_merges_with_site_policy(self):
        class FakeResp:
            def raise_for_status(self):
                return None

            def json(self):
                return {
                    "template": {
                        "containers": [
                            {
                                "env": [
                                    {"name": "ALLOWED_EMAILS", "value": "owner@example.com"},
                                    {
                                        "name": "OAUTH_CLIENT_ID",
                                        "value": "123-abc.apps.googleusercontent.com",
                                    },
                                ]
                            }
                        ]
                    }
                }

        class FakeApi:
            def get(self, url, timeout=8):
                return FakeResp()

        # Call real policy() unpatched via the module-level reference saved at import time.
        app.cache.clear()
        with (
            patch.dict(
                "os.environ",
                {"FILM_ALLOWED_EMAILS": "Friend1@Example.com, friend2@example.com"},
            ),
            patch.object(app, "api", return_value=FakeApi()),
        ):
            client_id, allowed = _ORIG_POLICY()
        self.assertEqual(client_id, "123-abc.apps.googleusercontent.com")
        self.assertEqual(
            allowed,
            {"owner@example.com", "friend1@example.com", "friend2@example.com"},
        )


_ORIG_POLICY = app.policy


if __name__ == "__main__":
    unittest.main()
