FROM node:26.14-alpine@sha256:0b8e30cad39525bc7475b098af04fae90f37a981945a51bc129288087ec9129f
WORKDIR /app/cloudflare
COPY cloudflare/main.mjs ./src/node/main.mjs
COPY cloudflare/.cloudflare/output/v0/workers/default/assets ./.cloudflare/output/v0/workers/default/assets
USER node
ENV STATS_DATA_DIR=/data STATS_LISTEN=unix:/run/stats/stats.sock STATS_AUTH=tailscale
STOPSIGNAL SIGTERM
CMD ["node", "src/node/main.mjs"]
