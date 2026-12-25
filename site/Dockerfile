FROM python:3.12-slim

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    SITE_DATA_DIR=/data \
    SITE_PUBLIC_DIR=/srv/site/public \
    SITE_STUDIO_DIR=/srv/site/studio

WORKDIR /srv/site

COPY requirements.txt ./
RUN pip install --no-cache-dir -r requirements.txt && \
    addgroup --system --gid 10001 appgroup && \
    adduser --system --uid 10001 --ingroup appgroup --no-create-home appuser && \
    mkdir -p /data && \
    chown 10001:10001 /data && \
    chmod 0700 /data

COPY --chown=10001:10001 app ./app
COPY --chown=10001:10001 public ./public
COPY --chown=10001:10001 studio ./studio

USER 10001:10001

EXPOSE 8080

HEALTHCHECK --interval=30s --timeout=5s --start-period=10s --retries=3 \
    CMD ["python", "-c", "import urllib.request; urllib.request.urlopen('http://127.0.0.1:8080/web/healthz', timeout=3)"]

CMD ["uvicorn", "app.main:app", "--host", "0.0.0.0", "--port", "8080", "--workers", "1", "--no-proxy-headers", "--no-access-log"]
