"""Liveness and readiness, as the platform's other backends answer them: /healthz needs nothing, /readyz is 503 when the database is down."""

import pytest


@pytest.mark.parametrize("path", ["/health", "/healthz"])
async def test_liveness_needs_nothing(client, path):
    r = await client.get(path)
    assert r.status_code == 200 and r.json() == {"status": "ok"}


async def test_readiness_is_ok_when_the_database_answers(client):
    r = await client.get("/readyz")
    assert r.status_code == 200 and r.json() == {"status": "ok", "checks": {"db": "ok"}}


async def test_readiness_is_503_when_the_database_is_down_and_leaks_nothing(client, monkeypatch):
    def broken():
        raise RuntimeError("password=hunter2 host=10.0.0.5")

    monkeypatch.setattr("app.main.SessionLocal", broken)
    r = await client.get("/readyz")
    assert r.status_code == 503 and r.json() == {"status": "degraded", "checks": {"db": "down"}}
    assert "hunter2" not in r.text
    assert (await client.get("/healthz")).status_code == 200  # liveness survives a database outage
