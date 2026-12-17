# syntax=docker/dockerfile:1
# ---------- Stage 1: builder ----------
# Builds wheels for every dependency so the runtime stage needs no pip cache or build tools.
FROM python:3.12-slim AS builder
WORKDIR /build
COPY requirements.txt .
RUN pip wheel --no-cache-dir --wheel-dir /wheels -r requirements.txt

# ---------- Stage 2: runtime ----------
FROM python:3.12-slim AS runtime

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    PORT=5000

WORKDIR /app

# Dependencies first: this layer is reused as long as requirements.txt doesn't change.
# The wheels are bind-mounted from the builder stage for this RUN only, so they never
# become an image layer (a COPY followed by `rm` would still ship them in the COPY layer).
RUN --mount=type=bind,from=builder,source=/wheels,target=/wheels \
    pip install --no-cache-dir --no-index --find-links=/wheels /wheels/* \
    && useradd --create-home --uid 10001 appuser

# App code last: editing code only rebuilds from here down.
COPY --chown=appuser:appuser app/ ./app/

USER appuser
EXPOSE 5000

HEALTHCHECK --interval=30s --timeout=3s --start-period=10s --retries=3 \
  CMD python -c "import urllib.request,sys; sys.exit(0 if urllib.request.urlopen('http://localhost:5000/health', timeout=2).status == 200 else 1)"

CMD ["gunicorn", "--bind", "0.0.0.0:5000", "--workers", "2", "--access-logfile", "-", "app.app:app"]
