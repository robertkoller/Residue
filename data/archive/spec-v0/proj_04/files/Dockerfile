FROM hexpm/elixir:1.16.3-erlang-26.2.5-debian-bookworm-20240612-slim AS builder

RUN apt-get update -y && apt-get install -y \
    build-essential \
    curl \
    git \
    pkg-config \
    libssl-dev \
    && rm -rf /var/lib/apt/lists/*

RUN curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y --default-toolchain 1.79.0
ENV PATH="/root/.cargo/bin:${PATH}"

WORKDIR /app

RUN mix local.hex --force && mix local.rebar --force
ENV MIX_ENV="prod"

COPY mix.exs mix.lock ./
RUN mix deps.get --only $MIX_ENV

COPY config config
RUN mix deps.compile

COPY native native
COPY priv priv
COPY lib lib
COPY assets assets

RUN mix assets.deploy
RUN mix compile
RUN mix release

FROM debian:bookworm-20240612-slim AS runner

RUN apt-get update -y && apt-get install -y \
    libstdc++6 \
    openssl \
    libncurses6 \
    ca-certificates \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /app
RUN mkdir -p /var/lib/baffleops/duckdb

COPY --from=builder /app/_build/prod/rel/baffle_ops ./

ENV HOME=/app
ENV DUCKDB_PARQUET_DIR=/var/lib/baffleops/duckdb
ENV PHX_SERVER=true

EXPOSE 8080

CMD ["/app/bin/baffle_ops", "start"]
