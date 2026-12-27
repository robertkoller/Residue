# Multi-stage build: cross-compile Zig edge decoder (<400KB) + Elixir/Phoenix monolith

FROM alpine:3.20 AS zig-builder
RUN apk add --no-cache curl xz
ARG ZIG_VERSION=0.13.0
RUN curl -fsSL https://ziglang.org/download/${ZIG_VERSION}/zig-linux-x86_64-${ZIG_VERSION}.tar.xz \
    | tar -xJ -C /usr/local \
    && ln -s /usr/local/zig-linux-x86_64-${ZIG_VERSION}/zig /usr/local/bin/zig

WORKDIR /edge
COPY edge/zig_decoder/ ./
RUN zig test src/neck_collar_ingestor.zig \
    && zig build-exe src/neck_collar_ingestor.zig -target aarch64-linux-musl -O ReleaseSmall -fstrip -fsingle-threaded --name neck_collar_ingestor \
    && test $(stat -c%s neck_collar_ingestor) -lt 409600

FROM hexpm/elixir:1.17.3-erlang-27.1-debian-bookworm-slim AS elixir-builder
RUN apt-get update -y && apt-get install -y build-essential git && rm -rf /var/lib/apt/lists/*
WORKDIR /app
ENV MIX_ENV=prod

COPY mix.exs mix.lock ./
RUN mix local.hex --force && mix local.rebar --force \
    && mix deps.get --only $MIX_ENV \
    && mix deps.compile

COPY config config
COPY lib lib
COPY priv priv
COPY assets assets
COPY --from=zig-builder /edge/neck_collar_ingestor /app/priv/edge/neck_collar_ingestor-aarch64

RUN mix assets.deploy && mix compile && mix release

FROM debian:bookworm-slim AS runtime
RUN apt-get update -y && apt-get install -y libstdc++6 openssl libncurses6 locales ca-certificates \
    && rm -rf /var/lib/apt/lists/*
WORKDIR /app
ENV LANG=C.UTF-8 MIX_ENV=prod PHX_SERVER=true

COPY --from=elixir-builder /app/_build/prod/rel/larkspur ./
RUN useradd --create-home larkspur && chown -R larkspur:larkspur /app
USER larkspur

EXPOSE 4000
CMD ["/app/bin/larkspur", "start"]
