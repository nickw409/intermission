# Edge image: Caddy plus the built web bundle and deploy/Caddyfile. Build context: the repo root.
#   docker build -f deploy/docker/web.Dockerfile --build-arg GIT_SHA=<sha> -t intermission-web:<sha> .
#
# Stage 1 builds the SPA with Node (pinned by digest, `npm ci` from the lockfile).
# Stage 2 takes the static caddy binary from Caddy's official image (pinned by digest).
# Runtime: distroless static, non-root, no shell. Caddy's official image is Alpine-based and
# ships a shell, so only its binary is used.
# Avoid BuildKit-only syntax: the owner's host builds with the classic builder.

FROM node:24.23.0-trixie-slim@sha256:83079001d4ca6bf276035aa1c7b819b9542fc87a858a4fdc52ccc014bbf92143 AS web
ENV NPM_CONFIG_UPDATE_NOTIFIER=false NPM_CONFIG_FUND=false NPM_CONFIG_AUDIT=false
WORKDIR /src/web
COPY web/package.json web/package-lock.json ./
# --ignore-scripts: no dependency install hooks run in the build (supply-chain hardening).
RUN npm ci --no-audit --no-fund --ignore-scripts
# The SPA imports a few shared definitions from ../contracts.
COPY contracts/ /src/contracts/
COPY web/ ./
RUN npm run build
# The Caddyfile passes through this stage so its mode is fixed (0644) whatever the build
# context's permissions are (COPY --chmod needs BuildKit).
COPY deploy/Caddyfile /out/Caddyfile
RUN chmod -R a+rX dist && chmod 0644 /out/Caddyfile

FROM caddy:2.11.9@sha256:ba5419d52b77fc3e52d78418342ed27f009d9d36dbae790d12a5dfbbde1b4ab7 AS caddy

FROM gcr.io/distroless/static-debian13:nonroot@sha256:8ce6dd87e9823c5b48dcfb2c8604714ccb351ce59607327bcc4957448da279b5
ARG GIT_SHA=unknown
LABEL org.opencontainers.image.title="intermission-web" \
      org.opencontainers.image.source="https://github.com/nickw409/intermission" \
      org.opencontainers.image.revision="${GIT_SHA}"
COPY --from=caddy /usr/bin/caddy /usr/local/bin/caddy
COPY --from=web /src/web/dist/ /srv/www/
COPY --from=web /out/Caddyfile /etc/caddy/Caddyfile
# Caddy keeps autosave config and state under XDG dirs; compose mounts /tmp as tmpfs.
ENV XDG_CONFIG_HOME=/tmp/caddy-config XDG_DATA_HOME=/tmp/caddy-data
USER 10004:10004
EXPOSE 8080
ENTRYPOINT ["/usr/local/bin/caddy"]
CMD ["run", "--config", "/etc/caddy/Caddyfile", "--adapter", "caddyfile"]
