"""The GitHub client: conditional requests, pagination and the App's installation tokens."""

import jwt
from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric import rsa

from claude_orchestrator.github import AppAuth

from .fake import API, FakeGitHub


def test_a_304_returns_the_cached_body():
    fake = FakeGitHub()
    fake.on("GET", "/repos/o/r/issues", [{"number": 1}], headers={"etag": '"v1"'})
    fake.on("GET", "/repos/o/r/issues", None, status=304)
    gh = fake.client()
    assert gh.get("/repos/o/r/issues") == [{"number": 1}]
    assert gh.get("/repos/o/r/issues") == [{"number": 1}]
    assert fake.requests[1][3]["If-None-Match"] == '"v1"'
    assert "If-None-Match" not in fake.requests[0][3]


def test_pagination_follows_the_next_link():
    fake = FakeGitHub()
    fake.on("GET", "/repos/o/r/issues/1/comments?per_page=100", [{"id": 1}],
            headers={"link": f'<{API}/repos/o/r/issues/1/comments?per_page=100&page=2>; rel="next", <x>; rel="last"'})
    fake.on("GET", "/repos/o/r/issues/1/comments?per_page=100&page=2", [{"id": 2}])
    assert [c["id"] for c in fake.client().paginate("/repos/o/r/issues/1/comments")] == [1, 2]


def test_installation_tokens_are_minted_per_installation_and_cached():
    key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
    pem = key.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8,
                            serialization.NoEncryption()).decode()
    fake = FakeGitHub()
    fake.on("GET", "/repos/o/r/installation", {"id": 42})
    fake.on("GET", "/repos/o/other/installation", {"id": 42})
    fake.on("POST", "/app/installations/42/access_tokens", {"token": "ghs_1", "expires_at": "2026-12-22T13:00:00Z"})
    now = [1797940800.0]  # 2026-12-22T12:00:00Z
    auth = AppAuth("123", pem, API, fake, clock=lambda: now[0])
    assert auth.token("o/r") == "ghs_1"
    assert auth.token("o/other") == "ghs_1"
    assert [r[1] for r in fake.requests if r[0] == "POST"] == [f"{API}/app/installations/42/access_tokens"]
    # Signed with the App's key, for its ID
    bearer = fake.requests[0][3]["Authorization"].split(" ", 1)[1]
    claims = jwt.decode(bearer, key.public_key(), algorithms=["RS256"], options={"verify_exp": False,
                                                                                 "verify_iat": False})
    assert claims["iss"] == "123"
    # Minted again 5 minutes before it expires
    now[0] += 3600 - 299
    auth.token("o/r")
    assert len([r for r in fake.requests if r[0] == "POST"]) == 2
