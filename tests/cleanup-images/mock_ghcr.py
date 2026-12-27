"""In-memory GitHub Packages and GHCR registry fixture for cleanup tests."""

import json
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlsplit


def digest(character):
    return "sha256:" + character * 64


LIVE = digest("a")
PREVIOUS = digest("b")
OLD = digest("c")
RELEASE = digest("d")
LIVE_CHILDREN = [digest("1"), digest("2")]
PREVIOUS_CHILDREN = [digest("3"), digest("4")]
OLD_CHILDREN = [digest("5"), digest("6")]


def version(identifier, name, manifest_digest, tags, created):
    return {
        "id": identifier,
        "name": name,
        "created_at": created,
        "metadata": {"container": {"digest": manifest_digest, "tags": tags}},
    }


VERSIONS = [
    version(1, "live", LIVE, ["live", "stable"], "2026-04-01T00:00:00Z"),
    version(2, "previous", PREVIOUS, ["previous"], "2026-03-01T00:00:00Z"),
    version(3, "old", OLD, ["old"], "2026-02-01T00:00:00Z"),
    version(4, "v1.0.0", RELEASE, ["v1.0.0"], "2026-01-01T00:00:00Z"),
]
for identifier, parent_digest, children, created in (
    (11, LIVE, LIVE_CHILDREN, "2026-04-01T00:00:00Z"),
    (20, PREVIOUS, PREVIOUS_CHILDREN, "2026-03-01T00:00:00Z"),
    (30, OLD, OLD_CHILDREN, "2026-02-01T00:00:00Z"),
):
    for offset, child in enumerate(children):
        VERSIONS.append(version(identifier + offset, child, child, [], created))

MANIFESTS = {
    LIVE: {"manifests": [{"digest": child} for child in LIVE_CHILDREN]},
    PREVIOUS: {"manifests": [{"digest": child} for child in PREVIOUS_CHILDREN]},
    OLD: {"manifests": [{"digest": child} for child in OLD_CHILDREN]},
    RELEASE: {"config": {}, "layers": []},
}
for child in LIVE_CHILDREN + PREVIOUS_CHILDREN + OLD_CHILDREN:
    MANIFESTS[child] = {"config": {}, "layers": []}

TAG_DIGESTS = {item["name"]: item["metadata"]["container"]["digest"] for item in VERSIONS}


class MockState:
    def __init__(self):
        self.requests = []
        self.delete_failures = set()
        self.unknown_digests = set()
        self.page_failures = {}
        self.registry_token = "registry-test-token"
        self.versions = list(VERSIONS)
        self.manifests = dict(MANIFESTS)
        self.tag_digests = dict(TAG_DIGESTS)


def set_versions(state, versions, manifests):
    state.versions = versions
    state.manifests = manifests
    state.tag_digests = {
        item["name"]: item["metadata"]["container"]["digest"] for item in versions
    }


class MockHandler(BaseHTTPRequestHandler):
    def log_message(self, format, *args):
        pass

    @property
    def state(self):
        return self.server.state

    def send_json(self, status, document, headers=None):
        payload = json.dumps(document).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(payload)))
        for name, value in (headers or {}).items():
            self.send_header(name, value)
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(payload)

    def manifest_digest(self, reference):
        return self.state.tag_digests.get(reference, reference)

    def do_HEAD(self):
        self.state.requests.append((self.command, self.path))
        path = urlsplit(self.path).path
        if path.startswith("/v2/") and "/manifests/" in path:
            manifest_digest = self.manifest_digest(path.rsplit("/", 1)[-1])
            if (
                manifest_digest in self.state.manifests
                and manifest_digest not in self.state.unknown_digests
            ):
                self.send_json(200, {}, {"Docker-Content-Digest": manifest_digest})
                return
        self.send_json(404, {"message": "not found"})

    def do_GET(self):
        self.state.requests.append((self.command, self.path))
        parsed = urlsplit(self.path)
        path = parsed.path
        if path == "/token":
            self.send_json(200, {"token": self.state.registry_token})
            return
        if "/packages/container/" in path and path.endswith("/versions"):
            query = parse_qs(parsed.query)
            page = int(query.get("page", ["1"])[0])
            per_page = int(query.get("per_page", ["100"])[0])
            if page in self.state.page_failures:
                self.send_json(
                    self.state.page_failures[page], {"message": "fixture page failure"}
                )
                return
            start = (page - 1) * per_page
            self.send_json(200, self.state.versions[start : start + per_page])
            return
        if path.startswith("/v2/") and "/manifests/" in path:
            manifest_digest = self.manifest_digest(path.rsplit("/", 1)[-1])
            if (
                manifest_digest in self.state.manifests
                and manifest_digest not in self.state.unknown_digests
            ):
                self.send_json(200, self.state.manifests[manifest_digest])
                return
        self.send_json(404, {"message": "not found"})

    def do_DELETE(self):
        self.state.requests.append((self.command, self.path))
        path = urlsplit(self.path).path
        identifier = None
        if "/versions/" in path:
            try:
                identifier = int(path.rsplit("/", 1)[-1])
            except ValueError:
                pass
        if identifier in self.state.delete_failures:
            self.send_json(500, {"message": "fixture delete failure"})
            return
        self.send_json(204, {})


def make_server():
    server = ThreadingHTTPServer(("127.0.0.1", 0), MockHandler)
    server.state = MockState()
    return server
