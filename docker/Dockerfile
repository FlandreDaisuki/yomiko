ARG ALPINE_TAG=3.25.1
ARG YOMIKO_BUILD_VERSION=dev

FROM alpine:${ALPINE_TAG} AS unicode-builder

RUN apk add --no-cache build-base utf8proc-dev

COPY src/utf8proc-nfkc.c /src/utf8proc-nfkc.c

RUN cc -std=c11 -O2 -Wall -Wextra -Werror \
      -o /usr/local/bin/utf8proc-nfkc /src/utf8proc-nfkc.c -lutf8proc

FROM alpine:${ALPINE_TAG} AS sqlite-builder

# FIXME: Migration 027 exceeds the CTE limit in SQLite 3.54.1. The CLI
# returns an error for successful .parameter commands when -bail is set.
RUN apk add --no-cache build-base
ADD --checksum=sha256:21d68e4a97f937f8af70e98b580c943d50ee8f4b2722a240951ba815b094f7f0 \
    https://codeload.github.com/sqlite/sqlite/tar.gz/refs/tags/version-3.53.7 /tmp/sqlite.tar.gz
WORKDIR /src
RUN tar -xzf /tmp/sqlite.tar.gz --strip-components=1 \
 && ./configure --disable-readline --disable-shared --disable-tcl \
 && make sqlite3 \
 && strip sqlite3

# BusyBox 1.38.0 rejects PUT and OPTIONS before CGI runs. Use Alpine 3.25's
# busybox-extras again when both HTTP status tests pass with that package.
FROM alpine:3.24.4 AS httpd

RUN apk add --no-cache busybox-extras

FROM alpine:${ALPINE_TAG} AS base

RUN apk add --no-cache \
    7zip \
    bash \
    curl \
    fd \
    imagemagick \
    imagemagick-jpeg \
    imagemagick-webp \
    jq \
    ripgrep \
    utf8proc \
 && addgroup -g 1000 yomiko \
 && adduser -u 1000 -G yomiko -h /home/yomiko -s /bin/bash -D yomiko \
 && chown -R yomiko:yomiko /home/yomiko

WORKDIR /home/yomiko

ENV PATH="/home/yomiko/bin:${PATH}"

COPY --from=httpd /bin/busybox-extras /usr/sbin/httpd
COPY --from=unicode-builder /usr/local/bin/utf8proc-nfkc /usr/local/bin/utf8proc-nfkc
COPY --from=sqlite-builder /src/sqlite3 /usr/bin/sqlite3
RUN sqlite3 -version

FROM base AS test

RUN apk add --no-cache shellcheck

COPY --chown=yomiko:yomiko . .

USER yomiko

CMD [ "/home/yomiko/tests/run.sh" ]

FROM base AS runtime-base

ARG YOMIKO_BUILD_VERSION

ENV YOMIKO_BUILD_VERSION="${YOMIKO_BUILD_VERSION}"

COPY --chown=yomiko:yomiko entrypoint.sh ./
COPY --chown=yomiko:yomiko bin/ ./bin/
COPY --chown=yomiko:yomiko cronjobs/ ./cronjobs/
COPY --chown=yomiko:yomiko lib/ ./lib/
COPY --chown=yomiko:yomiko migrations/ ./migrations/
COPY --chown=yomiko:yomiko server/ ./server/
COPY --chown=yomiko:yomiko web/ ./web/

USER yomiko

EXPOSE 80

HEALTHCHECK --interval=30s --timeout=10s --start-period=5s --retries=3 \
  CMD if [ "${YOMIKO_ENABLE_WEB:-true}" = "false" ]; then \
        test -f /home/yomiko/data/db.sqlite3; \
      else \
        curl -f http://localhost/health; \
      fi

CMD [ "/home/yomiko/entrypoint.sh" ]

FROM runtime-base AS debug

USER root

RUN apk add --no-cache shellcheck

USER yomiko

ENV YOMIKO_USERSCRIPT_NAME="Yomiko (Debug)"

COPY --chown=yomiko:yomiko debug/web/ ./web/
COPY --chown=yomiko:yomiko tests/bench-api-latency.sh /home/yomiko/bench-api-latency.sh

FROM runtime-base AS runtime

ENV YOMIKO_USERSCRIPT_NAME="Yomiko"

# Debug-only CGI endpoints must never be present in the production filesystem.
RUN test ! -e /home/yomiko/web/api/echo_inspector.sh
