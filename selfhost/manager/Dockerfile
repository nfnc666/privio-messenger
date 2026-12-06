# The Privio dashboard: a small Node program with the Docker command line
# beside it, and `age` for sealing backups.
#
# The Docker CLI and its compose and buildx plugins are taken from Docker's
# own image rather than installed from a package repository, so what this
# image contains is pinned by that image's tag.
FROM docker:29-cli AS docker-cli

FROM node:22-slim
RUN apt-get update \
 && apt-get install -y --no-install-recommends age git ca-certificates \
 && rm -rf /var/lib/apt/lists/*
COPY --from=docker-cli /usr/local/bin/docker /usr/local/bin/docker
COPY --from=docker-cli /usr/local/libexec/docker/cli-plugins /usr/local/libexec/docker/cli-plugins

WORKDIR /app
COPY package.json ./
COPY src ./src
COPY public ./public

ENV NODE_ENV=production
EXPOSE 8787
HEALTHCHECK --interval=30s --timeout=5s --retries=3 \
  CMD node -e "fetch('http://127.0.0.1:8787/').then(r=>process.exit(r.ok?0:1)).catch(()=>process.exit(1))"
CMD ["node", "src/server.mjs"]
