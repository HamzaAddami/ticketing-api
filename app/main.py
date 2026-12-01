from contextlib import asynccontextmanager
from time import perf_counter

from fastapi import FastAPI, Request
from fastapi.responses import JSONResponse, Response
from prometheus_client import (
    CONTENT_TYPE_LATEST,
    Counter,
    Gauge,
    Histogram,
    generate_latest,
)

from app.core.config import get_settings
from app.core.errors import DomainError
from app.db.init_db import init_db
from app.routers import admin, auth, events, health, reservations

settings = get_settings()

HTTP_REQUESTS = Counter(
    "http_requests_total",
    "Total number of HTTP requests.",
    ("method", "handler", "status"),
)
HTTP_REQUEST_DURATION = Histogram(
    "http_request_duration_seconds",
    "HTTP request duration in seconds.",
    ("method", "handler"),
)
HTTP_REQUESTS_IN_PROGRESS = Gauge(
    "http_requests_inprogress",
    "Number of HTTP requests currently being processed.",
)


@asynccontextmanager
async def lifespan(_app: FastAPI):
    init_db()
    yield


app = FastAPI(
    title=settings.app_name,
    version="1.0.0",
    lifespan=lifespan,
    # Hide the interactive docs in production (DOCS_ENABLED=false).
    docs_url="/docs" if settings.docs_enabled else None,
    redoc_url=None,
    openapi_url="/openapi.json" if settings.docs_enabled else None,
)


@app.middleware("http")
async def record_http_metrics(request: Request, call_next) -> Response:
    if request.url.path == "/metrics":
        return await call_next(request)

    start_time = perf_counter()
    status_code = 500
    HTTP_REQUESTS_IN_PROGRESS.inc()
    try:
        response = await call_next(request)
        status_code = response.status_code
        return response
    finally:
        route = request.scope.get("route")
        handler = getattr(route, "path", "unmatched")
        method = request.method
        HTTP_REQUESTS.labels(method, handler, str(status_code)).inc()
        HTTP_REQUEST_DURATION.labels(method, handler).observe(perf_counter() - start_time)
        HTTP_REQUESTS_IN_PROGRESS.dec()


@app.get("/metrics", include_in_schema=False)
def metrics() -> Response:
    return Response(generate_latest(), media_type=CONTENT_TYPE_LATEST)


@app.exception_handler(DomainError)
async def domain_error_handler(_request: Request, exc: DomainError) -> JSONResponse:
    return JSONResponse(status_code=exc.status_code, content={"detail": exc.detail})


app.include_router(health.router)
app.include_router(auth.router)
app.include_router(events.router)
app.include_router(reservations.router)
app.include_router(admin.router)