FROM node:22-alpine

WORKDIR /app

COPY package.json package-lock.json ./
RUN npm ci --omit=dev

COPY migrations ./migrations
COPY scripts ./scripts
COPY src ./src

ENV NODE_ENV=production
ENV PORT=8787
ENV HOST=0.0.0.0
ENV LIBRARY_STORAGE_DIR=/app/data/library
RUN mkdir -p "$LIBRARY_STORAGE_DIR" && chown node:node "$LIBRARY_STORAGE_DIR" && chmod 0700 "$LIBRARY_STORAGE_DIR"

USER node
EXPOSE 8787

HEALTHCHECK --interval=30s --timeout=5s --start-period=10s --retries=3 \
  CMD wget -qO- http://127.0.0.1:8787/healthz >/dev/null || exit 1

CMD ["node", "src/index.mjs"]
