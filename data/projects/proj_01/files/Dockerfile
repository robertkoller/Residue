FROM hexpm/elixir:1.16.2-erlang-26.2.5-debian-bookworm-20240513-slim AS build

RUN apt-get update -y && apt-get install -y --no-install-recommends \
    build-essential git curl ca-certificates libsqlite3-dev cmake pkg-config \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /app

ENV MIX_ENV=prod

RUN mix local.hex --force && mix local.rebar --force

COPY mix.exs mix.lock ./
COPY apps/brine_ledger/mix.exs apps/brine_ledger/mix.exs
RUN mix deps.get --only prod && mix deps.compile

COPY config config
COPY apps/brine_ledger apps/brine_ledger
RUN mix compile && mix assets.deploy && mix release brine_ledger

FROM debian:bookworm-slim AS runtime

ARG LITESTREAM_VERSION=v0.3.13
ARG TYPST_VERSION=v0.11.1

RUN apt-get update -y && apt-get install -y --no-install-recommends \
    libstdc++6 openssl libncurses6 locales ca-certificates sqlite3 curl xz-utils \
    && sed -i '/en_US.UTF-8/s/^# //g' /etc/locale.gen && locale-gen \
    && rm -rf /var/lib/apt/lists/*

RUN curl -fsSL "https://github.com/benbjohnson/litestream/releases/download/${LITESTREAM_VERSION}/litestream-${LITESTREAM_VERSION}-linux-amd64.tar.gz" \
    | tar -xz -C /usr/local/bin \
    && curl -fsSL "https://github.com/typst/typst/releases/download/${TYPST_VERSION}/typst-x86_64-unknown-linux-musl.tar.xz" \
    | tar -xJ --strip-components=1 -C /usr/local/bin typst-x86_64-unknown-linux-musl/typst

ENV LANG=en_US.UTF-8 \
    PHX_SERVER=true \
    CROCKLINE_DATA_DIR=/var/lib/crockline/tenants

RUN useradd --create-home --shell /bin/bash crockline \
    && mkdir -p /var/lib/crockline/tenants /etc/crockline \
    && chown -R crockline:crockline /var/lib/crockline

WORKDIR /opt/brine_ledger
COPY --from=build --chown=crockline:crockline /app/_build/prod/rel/brine_ledger ./
COPY --chown=crockline:crockline deploy/litestream.yml /etc/crockline/litestream.yml
COPY --chown=crockline:crockline schema.sql /opt/brine_ledger/schema.sql

USER crockline
EXPOSE 4000

CMD ["/bin/sh", "-c", "litestream replicate -config /etc/crockline/litestream.yml -exec '/opt/brine_ledger/bin/brine_ledger start'"]
