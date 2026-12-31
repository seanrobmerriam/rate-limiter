# syntax=docker/dockerfile:1

FROM erlang:28 AS build
WORKDIR /src

# Fetch and build dependencies first so they are cached between code changes.
COPY rebar.config rebar.lock ./
RUN rebar3 as prod compile --deps_only

COPY config ./config
COPY src ./src
RUN rebar3 as prod release

# Same Debian base as the build image, without the compilers.
FROM erlang:28-slim
RUN useradd --system --uid 10001 --home-dir /data limiter \
    && mkdir -p /data && chown limiter /data
COPY --from=build /src/_build/prod/rel/rate_limiter /opt/rate_limiter
USER limiter
WORKDIR /data
# The release writes its expanded config at boot; keep it out of /opt.
ENV PORT=8080 \
    DATA_DIR=/data/mnesia \
    HOME=/data \
    RELX_OUT_FILE_PATH=/tmp
VOLUME /data
EXPOSE 8080
CMD ["/opt/rate_limiter/bin/rate_limiter", "foreground"]
