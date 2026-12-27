FROM ruby:3.3.4-slim-bookworm

ENV RAILS_ENV=production \
    BUNDLE_WITHOUT="development:test" \
    BUNDLE_PATH="/usr/local/bundle" \
    HOME="/home/kinsward"

RUN apt-get update -qq && \
    apt-get install -y --no-install-recommends \
      build-essential \
      libpq-dev \
      postgresql-client \
      libvips42 \
      poppler-utils \
      libreoffice-writer-nogui \
      fonts-liberation \
      fonts-dejavu-core \
      curl \
      git && \
    rm -rf /var/lib/apt/lists/*

RUN groupadd --gid 1000 kinsward && \
    useradd --uid 1000 --gid 1000 --create-home --shell /bin/bash kinsward

WORKDIR /app

COPY Gemfile Gemfile.lock ./
RUN bundle install --jobs 4 --retry 3

COPY . .

RUN mkdir -p /app/tmp/pids /app/tmp/cache /app/log && \
    chown -R kinsward:kinsward /app /home/kinsward

USER kinsward

RUN SECRET_KEY_BASE_DUMMY=1 bundle exec rails assets:precompile

EXPOSE 3000

CMD ["bundle", "exec", "puma", "-C", "config/puma.rb"]
