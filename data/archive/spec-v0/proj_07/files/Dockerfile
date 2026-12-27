FROM hexpm/elixir:1.16.2-erlang-26.2.5-debian-bookworm-20240513-slim AS build

RUN apt-get update -y && apt-get install -y --no-install-recommends \
    build-essential git curl ca-certificates libsqlite3-dev \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /app
ENV MIX_ENV=prod

RUN mix local.hex --force && mix local.rebar --force

COPY mix.exs mix.lock ./
RUN mix deps.get --only $MIX_ENV
RUN mkdir config
COPY config/config.exs config/prod.exs config/
RUN mix deps.compile

COPY priv priv
COPY lib lib
COPY assets assets
RUN mix assets.deploy
RUN mix compile
COPY config/runtime.exs config/
RUN mix release

FROM debian:bookworm-20240513-slim AS runtime

RUN apt-get update -y && apt-get install -y --no-install-recommends \
    libstdc++6 openssl libncurses6 locales ca-certificates sqlite3 curl \
    && rm -rf /var/lib/apt/lists/*

ADD https://github.com/benbjohnson/litestream/releases/download/v0.3.13/litestream-v0.3.13-linux-amd64.tar.gz /tmp/litestream.tar.gz
RUN tar -C /usr/local/bin -xzf /tmp/litestream.tar.gz && rm /tmp/litestream.tar.gz

RUN sed -i '/en_US.UTF-8/s/^# //g' /etc/locale.gen && locale-gen
ENV LANG=en_US.UTF-8
ENV PHX_SERVER=true

WORKDIR /app
RUN mkdir -p /data/tenants

COPY --from=build /app/_build/prod/rel/camberline ./
COPY config/litestream.yml /etc/litestream.yml

CMD ["litestream", "replicate", "-config", "/etc/litestream.yml", "-exec", "/app/bin/camberline start"]
