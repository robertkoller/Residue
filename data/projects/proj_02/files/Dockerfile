FROM hexpm/elixir:1.16.2-erlang-26.2.5-debian-bookworm-20240130-slim AS builder

RUN apt-get update -y && apt-get install -y --no-install-recommends \
    build-essential curl git ca-certificates pkg-config unzip \
    && rm -rf /var/lib/apt/lists/*

ENV RUSTUP_HOME=/usr/local/rustup \
    CARGO_HOME=/usr/local/cargo \
    PATH=/usr/local/cargo/bin:$PATH

RUN curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y --default-toolchain 1.77.2 --profile minimal

RUN curl -fsSL -o /tmp/libduckdb.zip https://github.com/duckdb/duckdb/releases/download/v0.10.2/libduckdb-linux-amd64.zip \
    && unzip /tmp/libduckdb.zip -d /usr/local/lib \
    && ldconfig \
    && rm /tmp/libduckdb.zip

WORKDIR /app
ENV MIX_ENV=prod

RUN mix local.hex --force && mix local.rebar --force

COPY mix.exs mix.lock ./
RUN mix deps.get --only $MIX_ENV
RUN mkdir config
COPY config/config.exs config/${MIX_ENV}.exs config/
RUN mix deps.compile

COPY priv priv
COPY native native
COPY lib lib
COPY assets assets

RUN mix assets.deploy
RUN mix compile

COPY config/runtime.exs config/
RUN mix release boleline

FROM debian:bookworm-slim AS runner

RUN apt-get update -y && apt-get install -y --no-install-recommends \
    libstdc++6 openssl libncurses6 locales ca-certificates \
    && sed -i '/en_US.UTF-8/s/^# //g' /etc/locale.gen && locale-gen \
    && rm -rf /var/lib/apt/lists/*

COPY --from=builder /usr/local/lib/libduckdb.so /usr/local/lib/libduckdb.so
RUN ldconfig

ENV LANG=en_US.UTF-8 \
    LANGUAGE=en_US:en \
    LC_ALL=en_US.UTF-8 \
    MIX_ENV=prod

WORKDIR /app
RUN useradd --create-home --shell /bin/bash boleline
COPY --from=builder --chown=boleline:boleline /app/_build/prod/rel/boleline ./

USER boleline
EXPOSE 4000

ENTRYPOINT ["/app/bin/boleline"]
CMD ["start"]