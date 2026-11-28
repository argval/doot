# The Doot server in one container. Build from this folder:
#   docker build -t doot-server .
# Run it with a volume for the database and the settings as environment variables:
#   docker run -p 8787:8787 -v doot-data:/data --env-file .env doot-server
# The server speaks plain HTTP. Put it behind a host or proxy that adds HTTPS.
FROM oven/bun:1.4.4-slim

WORKDIR /app
# The server has no runtime dependencies: it uses only Bun's own modules.
COPY package.json bun.lock tsconfig.json ./
COPY src ./src

ENV NODE_ENV=production \
    HOST=0.0.0.0 \
    PORT=8787 \
    DOOT_DB=/data/doot.sqlite

# The database lives on a volume, owned by the image's non-root user.
RUN mkdir -p /data && chown bun:bun /data
USER bun
VOLUME /data
EXPOSE 8787

HEALTHCHECK --interval=30s --timeout=5s --start-period=10s --retries=3 \
  CMD bun -e "fetch('http://127.0.0.1:' + (process.env.PORT || 8787) + '/healthz').then((r) => process.exit(r.ok ? 0 : 1), () => process.exit(1))"

# Bun runs as process 1 and gets SIGTERM on `docker stop`, so open sessions save their usage.
CMD ["bun", "run", "src/main.ts"]
