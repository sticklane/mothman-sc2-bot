"""Authenticated film room. No user-provided storage names or redirects."""

import json
import os
import re
import secrets
import threading
import time
from pathlib import Path

import cachecontrol
import film_feedback
import google.auth
import requests
from flask import Flask, Response, abort, g, jsonify, make_response, request
from google.auth.exceptions import GoogleAuthError
from google.auth.transport.requests import AuthorizedSession, Request
from google.oauth2 import id_token
from objects import MEDIA, NOTES, Conflict, get, put, read

app = Flask(__name__)
app.config["MAX_CONTENT_LENGTH"] = 32768
ORIGIN = "https://mothman-film-329000244472.us-central1.run.app"
ORIGINS = frozenset(
    {
        ORIGIN,
        "https://mothman-film-uc2et4bdta-uc.a.run.app",
        "https://mothman.foosballzones.com",
    }
)
IAP_HEADER = "X-Goog-IAP-JWT-Assertion"
IAP_ISSUER = "https://cloud.google.com/iap"
IAP_AUDIENCE = "/projects/329000244472/locations/us-central1/services/mothman-film"
IAP_CERTS_URL = "https://www.gstatic.com/iap/verify/public_key-jwk"
SITE = "https://run.googleapis.com/v2/projects/fooszone/locations/us-central1/services/site"
COOKIE = "__Host-film"
NONCE = "__Host-challenge"
HOME = Path(__file__).parent
LOGIN = (HOME / "login.html").read_text()
ATLAS = (HOME / "atlas.html").read_text()
PLAYER = (HOME.parent / "drill_gallery.html").read_text()
CATALOG = film_feedback.catalog()
certs = Request(session=cachecontrol.CacheControl(requests.Session()))
lock = threading.Lock()
cache = {}
sessions = threading.local()


def api():
    if not hasattr(sessions, "client"):
        credentials, _ = google.auth.default(
            scopes=["https://www.googleapis.com/auth/cloud-platform"]
        )
        sessions.client = AuthorizedSession(credentials)
    return sessions.client


def cached(key, seconds, load):
    with lock:
        if key not in cache or cache[key][0] < time.monotonic():
            value = load()
            cache[key] = (time.monotonic() + seconds, value)
        return cache[key][1]


def policy():
    def load():
        r = api().get(SITE, timeout=8)
        r.raise_for_status()
        env = {
            e["name"]: e.get("value", "")
            for e in r.json()["template"]["containers"][0]["env"]
        }
        allowed = {
            x.strip().lower() for x in env["ALLOWED_EMAILS"].split(",") if x.strip()
        }
        allowed.update(
            x.strip().lower()
            for x in re.split(r"[,;\s]+", os.environ.get("FILM_ALLOWED_EMAILS", ""))
            if x.strip()
        )
        client = env["OAUTH_CLIENT_ID"]
        if not allowed or not re.fullmatch(
            r"[a-z0-9-]+\.apps\.googleusercontent\.com", client
        ):
            abort(503)
        return client, allowed

    return cached("site", 30, load)


def library():
    return cached("library", 30, lambda: read(api(), MEDIA, "library.json")[0])


def elo_snapshot():
    return cached("elo", 30, lambda: read(api(), MEDIA, "elo.json", {})[0])


def _local_state_fallback():
    try:
        candidates = (
            HOME / "state.json",
            HOME.parents[2] / "memory" / "state.json",
        )
    except IndexError:
        candidates = (HOME / "state.json",)
    for path in candidates:
        if path.is_file():
            try:
                data = json.loads(path.read_text(encoding="utf-8"))
                if isinstance(data, dict) and data.get("schema") == "mothman-state/v1":
                    return data
            except (OSError, ValueError):
                continue
    return {}


def state_snapshot():
    def load():
        data = read(api(), MEDIA, "state.json", {})[0]
        if isinstance(data, dict) and data:
            return data
        return _local_state_fallback()

    return cached("state_snapshot", 30, load)


def identity(token, challenge=None):
    if not token or not isinstance(token, str) or len(token) > 4096:
        return None
    client, allowed = policy()
    try:
        claims = id_token.verify_oauth2_token(token, certs, audience=client)
    except (ValueError, GoogleAuthError):
        return None
    if challenge is not None and (not challenge or claims.get("nonce") != challenge):
        return None
    email = claims.get("email", "").lower()
    if claims.get("email_verified") is not True or email not in allowed:
        return None
    if not claims.get("sub") or claims.get("exp", 0) <= time.time():
        return None
    return claims


def iap_identity(assertion):
    if not assertion or not isinstance(assertion, str) or len(assertion) > 8192:
        return None
    _, allowed = policy()
    try:
        claims = id_token.verify_token(
            assertion,
            certs,
            audience=IAP_AUDIENCE,
            certs_url=IAP_CERTS_URL,
        )
    except (ValueError, GoogleAuthError):
        return None
    if claims.get("iss") != IAP_ISSUER:
        return None
    email = claims.get("email", "").lower()
    if email not in allowed:
        return None
    if not claims.get("sub") or claims.get("exp", 0) <= time.time():
        return None
    return claims


@app.after_request
def secure(r):
    r.headers["Cache-Control"] = "private, no-store"
    r.headers["X-Content-Type-Options"] = "nosniff"
    r.headers["Referrer-Policy"] = "strict-origin-when-cross-origin"
    r.headers["Cross-Origin-Opener-Policy"] = "same-origin-allow-popups"
    r.headers["Cross-Origin-Resource-Policy"] = "same-origin"
    nonce = getattr(g, "nonce", "")
    r.headers["Content-Security-Policy"] = (
        "default-src 'self'; frame-ancestors 'none'; base-uri 'none'; object-src 'none'; "
        "form-action 'self'; img-src 'self' data: blob:; media-src 'self' blob:; "
        f"script-src 'nonce-{nonce}' https://accounts.google.com/gsi/; "
        "style-src 'self' 'unsafe-inline' https://accounts.google.com/gsi/; "
        "frame-src https://accounts.google.com/gsi/; connect-src 'self' https://accounts.google.com/gsi/"
    )
    return r


@app.before_request
def access():
    g.nonce = secrets.token_urlsafe(24)
    if request.method == "POST" and (
        request.headers.get("Origin") not in ORIGINS or not request.is_json
    ):
        abort(403)
    if request.path in ("/health", "/login", "/logout"):
        return None
    g.user = iap_identity(request.headers.get(IAP_HEADER)) or identity(
        request.cookies.get(COOKIE)
    )
    if not g.user:
        if request.method != "GET" or request.path not in ("/", "/atlas"):
            abort(401)
        client, _ = policy()
        challenge = secrets.token_urlsafe(24)
        response = make_response(
            LOGIN.replace("@CLIENT@", client)
            .replace("@CHALLENGE@", challenge)
            .replace("@NONCE@", g.nonce)
        )
        response.set_cookie(
            NONCE, challenge, secure=True, httponly=True, samesite="Lax", max_age=600
        )
        return response
    return None


def body():
    data = request.get_json()
    if not isinstance(data, dict):
        abort(400)
    return data


@app.post("/login")
def login():
    token = body().get("credential")
    user = identity(token, request.cookies.get(NONCE, ""))
    if not user:
        abort(403)
    r = make_response("", 204)
    r.set_cookie(
        COOKIE,
        token,
        secure=True,
        httponly=True,
        samesite="Lax",
        max_age=int(user["exp"] - time.time()),
    )
    r.delete_cookie(NONCE, secure=True, httponly=True, samesite="Lax")
    return r


@app.post("/logout")
def logout():
    r = make_response("", 204)
    r.delete_cookie(COOKIE, secure=True, httponly=True, samesite="Lax")
    return r


@app.get("/health")
def health():
    return "ok"


@app.get("/")
def player():
    return (
        PLAYER.replace("<script>", f'<script nonce="{g.nonce}">')
        .replace("<body>", '<body data-cloud="true">')
        .replace("<header>", '<header data-cloud="true">')
    )


@app.get("/atlas")
def atlas():
    return ATLAS.replace("@NONCE@", g.nonce)


@app.get("/elo.json")
def elo():
    data = elo_snapshot()
    return jsonify(data if isinstance(data, dict) else {})


@app.get("/state.json")
def memory_state():
    data = state_snapshot()
    return jsonify(data if isinstance(data, dict) else {})


@app.get("/index")
def index():
    doc = library()
    return jsonify(clips=doc["clips"], scenarios=doc["scenarios"], missing=[])


def public(notes):
    return [
        dict(
            {k: v for k, v in n.items() if k not in ("owner", "request_id")},
            mine=n["owner"] == g.user["sub"],
        )
        for n in notes
    ]


def active_clip_keys(doc=None):
    data = library() if doc is None else doc
    return {
        row["key"]
        for row in data.get("clips", ())
        if isinstance(row, dict) and isinstance(row.get("key"), str)
    }


def active_notes(notes, doc=None):
    keys = active_clip_keys(doc)
    return [n for n in notes if isinstance(n, dict) and n.get("clip") in keys]


def note_id_floor(notes, doc):
    """Return highest previously used note ID across active notes, notes_meta, and library."""
    max_active = max(
        (n["id"] for n in notes if isinstance(n, dict) and type(n.get("id")) is int),
        default=0,
    )
    lib_floor = doc.get("min_note_id", 0) if isinstance(doc, dict) else 0
    if type(lib_floor) is not int or lib_floor < 0:
        lib_floor = 0
    meta, _ = read(api(), NOTES, "notes_meta.json", {})
    meta_floor = meta.get("min_note_id", 0) if isinstance(meta, dict) else 0
    if type(meta_floor) is not int or meta_floor < 0:
        meta_floor = 0
    return max(max_active, lib_floor, meta_floor)


@app.get("/state")
@app.get("/comments.json")
def state():
    doc = library()
    notes = public(active_notes(read(api(), NOTES, "notes.json", [])[0], doc))
    if request.path == "/comments.json":
        return jsonify(notes)
    return jsonify(
        notes=notes,
        ready=doc["ready"],
        views=doc["views"],
        followup=[g for g in doc["clips"] if g.get("job")],
    )


@app.get("/media/<name>")
def media(name):
    path = library()["files"].get(name)
    if not path or not re.fullmatch(r"media/[a-f0-9]{64}\.(jpg|webp|mp4)", path):
        abort(404)
    headers = {}
    if "Range" in request.headers:
        value = request.headers["Range"]
        if not re.fullmatch(r"bytes=\d{0,12}-\d{0,12}", value):
            abort(416)
        headers["Range"] = value
    r = get(api(), MEDIA, path, headers=headers, stream=True)
    if r.status_code not in (200, 206, 416):
        r.close()
        abort(502)

    def chunks():
        try:
            yield from r.iter_content(128 * 1024)
        finally:
            r.close()

    response = Response(
        chunks(),
        status=r.status_code,
        headers={
            k: r.headers[k]
            for k in (
                "Content-Type",
                "Content-Range",
                "Accept-Ranges",
                "Content-Length",
            )
            if k in r.headers
        },
    )
    response.call_on_close(r.close)
    return response


def new_note(data):
    doc = library()
    row = next((r for r in doc["clips"] if r["key"] == data.get("clip")), None)
    text, tick, front = data.get("text"), data.get("loop"), data.get("front")
    if not row or not isinstance(text, str) or not text.strip() or len(text) > 4000:
        abort(400)
    meta = doc["ready"][row["key"]]
    if (
        type(tick) is not int
        or not meta["first"] <= tick <= meta["last"]
        or (tick - meta["first"]) % meta["step"]
    ):
        abort(400)
    if front is not None and (
        type(front) is not int or not 1 <= front <= len(row["fronts"])
    ):
        abort(400)
    try:
        sid, basis = film_feedback.route(row, text, CATALOG, data.get("scenario"))
    except (TypeError, ValueError):
        abort(400)
    uid = data.get("request_id")
    if not isinstance(uid, str) or not re.fullmatch("[a-f0-9-]{36}", uid):
        abort(400)
    context = {
        k: row.get(k)
        for k in (
            "sha",
            "rev",
            "map",
            "collection",
            "category",
            "race",
            "enemy",
            "match_id",
            "result",
            "description",
            "start",
            "end",
            "player_slot",
        )
    }
    context.update(
        front=front,
        location=row["fronts"][front - 1]["xy"] if front else row.get("center"),
    )
    return {
        "clip": row["key"],
        "name": row["name"],
        "body": text.strip(),
        "loop": tick,
        "context": context,
        "scenario": sid,
        "basis": basis,
        "created": int(time.time()),
        "owner": g.user["sub"],
        "request_id": uid,
        "resolution": None,
        "report": None,
        "version": 1,
    }


@app.post("/comment")
@app.post("/status")
def change():
    data = body()
    doc = library()
    keys = active_clip_keys(doc)
    incoming = new_note(data) if request.path == "/comment" else None
    for _ in range(5):
        notes, generation = read(api(), NOTES, "notes.json", [])
        if incoming:
            if any(
                n["owner"] == incoming["owner"]
                and n["request_id"] == incoming["request_id"]
                for n in notes
            ):
                return jsonify(public(active_notes(notes, doc)))
            if len(notes) >= 3000:
                abort(429)
            next_id = note_id_floor(notes, doc) + 1
            notes.insert(0, dict(incoming, id=next_id))
        else:
            if (
                data.get("status") not in ("withdraw", "reopen")
                or type(data.get("id")) is not int
            ):
                abort(400)
            n = next(
                (
                    i
                    for i in notes
                    if i["id"] == data["id"]
                    and i["owner"] == g.user["sub"]
                    and i.get("clip") in keys
                ),
                None,
            )
            if not n:
                abort(403)
            n["version"] += 1
            n["resolution"] = "Withdrawn" if data["status"] == "withdraw" else None
            n["report"] = None
        try:
            put(api(), NOTES, "notes.json", generation, notes)
            return jsonify(public(active_notes(notes, doc)))
        except Conflict:
            continue
    abort(409)
