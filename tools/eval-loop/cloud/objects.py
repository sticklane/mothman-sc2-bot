"""Small GCS JSON API client. A generation always travels with its bytes."""

import json
from urllib.parse import quote

MEDIA = "fooszone-mothman-film"
NOTES = "fooszone-mothman-notes"
API = "https://storage.googleapis.com"


class Conflict(Exception):
    """Another writer published first."""


def get(session, bucket, name, **kw):
    return session.get(
        f"{API}/storage/v1/b/{bucket}/o/{quote(name, safe='')}",
        params={"alt": "media"},
        timeout=35,
        **kw,
    )


def read(session, bucket, name, default=None):
    r = get(session, bucket, name)
    if r.status_code == 404 and default is not None:
        return default, "0"
    r.raise_for_status()
    return r.json(), r.headers["x-goog-generation"]


def put(session, bucket, name, generation, data, mime="application/json"):
    if mime == "application/json":
        data = json.dumps(data, separators=(",", ":"), allow_nan=False).encode()
    r = session.post(
        f"{API}/upload/storage/v1/b/{bucket}/o",
        params={"uploadType": "media", "name": name, "ifGenerationMatch": generation},
        headers={"Content-Type": mime},
        data=data,
        timeout=120,
    )
    if r.status_code == 412:
        raise Conflict
    r.raise_for_status()
    return r.json()
