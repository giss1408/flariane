import asyncio
import contextlib
import logging
from collections.abc import AsyncIterator

from fastapi import FastAPI, Request, Response
from fastapi.middleware.cors import CORSMiddleware
from fastapi.middleware.gzip import GZipMiddleware
from fastapi.responses import JSONResponse
from sqlalchemy import text

from app.config import get_settings
from app.db import SessionLocal
from app import tasks
from app.errors import install_error_handlers
from app.routers import (
    admin_backoffice,
    admin_orders,
    admin_shipments,
    auth_admin,
    auth_customer,
    customer,
    files,
    internal,
    legal,
    setup,
    webhooks,
)

logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(name)s %(message)s")


async def _inline_scheduler() -> None:
    """Without a Celery worker (free hosting), run the periodic jobs inside the API process.
    They only run while the instance is awake, which is fine for testing."""
    log = logging.getLogger("flariane.scheduler")
    ticks = 0
    while True:
        # Runs once right after start-up (free hosting wakes up on demand), then every 5 minutes.
        for name, every in (("expire_quotes", 1), ("cancel_unpaid_orders", 1), ("purge_idempotency_keys", 12)):
            if ticks % every == 0:
                try:
                    await tasks.TASKS[name]()
                except Exception:
                    log.exception("scheduled task %s failed", name)
        await asyncio.sleep(300)
        ticks += 1


@contextlib.asynccontextmanager
async def lifespan(_: FastAPI) -> AsyncIterator[None]:
    job = asyncio.create_task(_inline_scheduler()) if get_settings().task_mode == "inline" else None
    yield
    if job:
        job.cancel()


def _init_sentry(dsn: str, env: str) -> None:
    import sentry_sdk

    sentry_sdk.init(
        dsn=dsn,
        environment=env,
        send_default_pii=False,
        max_request_body_size="never",  # bodies hold passwords and phone numbers
        traces_sample_rate=0,
    )


def create_app() -> FastAPI:
    s = get_settings()
    if s.sentry_dsn:
        _init_sentry(s.sentry_dsn, s.env)
    prod = s.env == "prod"
    if prod and s.storage_mode == "local":
        logging.getLogger("flariane").error(
            "FLR_STORAGE_MODE=local in production: cart screenshots are lost at every restart. Configure S3/R2 (FLR_STORAGE_MODE=s3)"
        )
    if prod and s.setup_token:
        # /setup/reset-admin can take over the super admin account while this is set.
        logging.getLogger("flariane").warning("FLR_SETUP_TOKEN is set in production: remove it once the first super admin exists")

    app = FastAPI(
        title="Flariane API",
        lifespan=lifespan,
        docs_url=None if prod else "/docs",
        redoc_url=None,
        openapi_url=None if prod else "/openapi.json",
    )
    # Mobile data is expensive in Abidjan: compress JSON responses (images are already compressed).
    app.add_middleware(GZipMiddleware, minimum_size=800)
    app.add_middleware(
        CORSMiddleware,
        allow_origins=s.cors_origins,  # explicit list, never "*"
        allow_credentials=True,
        allow_methods=["GET", "POST", "PUT", "PATCH", "DELETE"],
        allow_headers=["Authorization", "Content-Type"],
    )

    @app.middleware("http")
    async def security_headers(request: Request, call_next):  # type: ignore[no-untyped-def]
        response: Response = await call_next(request)
        response.headers["X-Content-Type-Options"] = "nosniff"
        response.headers["Referrer-Policy"] = "no-referrer"
        response.headers.setdefault("X-Frame-Options", "DENY")
        response.headers.setdefault("Cache-Control", "no-store")
        if prod:
            response.headers["Strict-Transport-Security"] = "max-age=63072000; includeSubDomains"
        return response

    install_error_handlers(app)
    for module in (auth_customer, auth_admin, customer, admin_orders, admin_shipments, admin_backoffice, webhooks, files, setup, legal, internal):
        app.include_router(module.router)

    @app.get("/health", include_in_schema=False)  # Render's health check
    @app.get("/healthz", include_in_schema=False)  # the platform standard
    async def health() -> dict[str, str]:
        return {"status": "ok"}

    @app.get("/readyz", include_in_schema=False)
    async def readyz() -> JSONResponse:
        """Readiness for monitoring: 503 when the database does not answer. Names the dependency, never the error."""
        try:
            async with SessionLocal() as session:
                await session.execute(text("SELECT 1"))
        except Exception:  # noqa: BLE001: any failure means "not ready"
            return JSONResponse({"status": "degraded", "checks": {"db": "down"}}, status_code=503)
        return JSONResponse({"status": "ok", "checks": {"db": "ok"}})

    return app


app = create_app()
