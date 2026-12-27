FROM python:3.11-slim

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    PORCHTALLY_DB_PATH=/data/porchtally.db

RUN apt-get update && apt-get install -y --no-install-recommends \
    tesseract-ocr \
    tesseract-ocr-eng \
    sqlite3 \
    curl \
    ca-certificates \
    && rm -rf /var/lib/apt/lists/*

ARG LITESTREAM_VERSION=v0.3.13
RUN curl -fsSL "https://github.com/benbjohnson/litestream/releases/download/${LITESTREAM_VERSION}/litestream-${LITESTREAM_VERSION}-linux-amd64.tar.gz" \
    | tar -xz -C /usr/local/bin

WORKDIR /srv/porchtally

RUN pip install --no-cache-dir \
    fastapi==0.111.0 \
    uvicorn[standard]==0.30.1 \
    pydantic==2.7.4 \
    python-multipart==0.0.9 \
    pytesseract==0.3.10 \
    pillow==10.3.0

COPY schema.sql /srv/porchtally/schema.sql
COPY backend/app /srv/porchtally/app

RUN mkdir -p /data

EXPOSE 8000

# Single-worker uvicorn avoids multi-process SQLite lock storms alongside Litestream.
CMD ["sh", "-c", "litestream restore -if-replica-exists ${PORCHTALLY_DB_PATH} && sqlite3 ${PORCHTALLY_DB_PATH} < /srv/porchtally/schema.sql && exec litestream replicate -exec 'uvicorn app.main:app --host 0.0.0.0 --port 8000 --workers 1'"]
