FROM docker.io/library/node:26.14-bookworm-slim@sha256:c54438ba7af5c051f986abcbd084d07111a0c442343f3c27941806a4dddcb57c
WORKDIR /orange
COPY orange/package.json orange/pnpm-lock.yaml orange/pnpm-workspace.yaml ./
RUN npm install --global --no-audit --no-fund "$(node -p 'require("./package.json").packageManager')" && pnpm install --frozen-lockfile --prod --ignore-scripts && ln -s /orange/node_modules/open-orange/dist/bin.js /usr/local/bin/orange
WORKDIR /app
COPY --chown=node:node app/ /app/
ENV NODE_ENV=production PORT=8080
EXPOSE 8080
USER node
CMD ["orange", "serve", "--config", "stats.jsonc", "--config", "observe.jsonc"]
