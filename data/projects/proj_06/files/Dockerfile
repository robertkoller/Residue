# syntax=docker/dockerfile:1

# DuckDB via cgo requires gcc/g++ and native arch builds; cross-compiling from macOS arm64
# to linux/amd64 is slow under QEMU, so CI builds this natively on ubuntu-latest.
FROM golang:1.23-bookworm AS builder

RUN apt-get update && apt-get install -y --no-install-recommends \
    build-essential \
    ca-certificates \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download

COPY . .
RUN go install github.com/a-h/templ/cmd/templ@latest && templ generate
RUN CGO_ENABLED=1 GOOS=linux go build -trimpath -ldflags="-s -w" -o /out/battenboxd ./cmd/battenboxd

FROM debian:bookworm-slim

RUN apt-get update && apt-get install -y --no-install-recommends \
    ca-certificates \
    libstdc++6 \
    && rm -rf /var/lib/apt/lists/*

RUN useradd --system --create-home --home-dir /var/lib/battenbox battenbox
USER battenbox

COPY --from=builder /out/battenboxd /usr/local/bin/battenboxd

ENV BATTENBOX_LISTEN_ADDR=:8080
ENV BATTENBOX_DUCKDB_DIR=/var/lib/battenbox/duckdb
EXPOSE 8080

ENTRYPOINT ["/usr/local/bin/battenboxd"]
