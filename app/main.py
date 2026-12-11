import os
from fastapi import FastAPI

APP_VERSION = os.getenv("APP_VERSION", "0.1.0")

app = FastAPI(
    title="DevSecOps GitOps Demo Service",
    version=APP_VERSION,
    docs_url=None,
    redoc_url=None,
    openapi_url=None,
)


@app.get("/health", tags=["health"])
def health() -> dict[str, str]:
    """Liveness and readiness healthcheck endpoint."""
    return {
        "status": "healthy",
        "service": "devsecops-fastapi",
        "version": APP_VERSION,
    }


@app.get("/", tags=["root"])
def root() -> dict[str, str]:
    """Basic service metadata endpoint."""
    return {
        "message": "Local DevSecOps & GitOps FastAPI Service",
        "version": APP_VERSION,
    }
