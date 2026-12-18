# syntax=docker/dockerfile:1.10
#
# Rocketpod's one image (docs/DEPLOY.md): the Hono API + React UI + background worker, and the
# migrate one-shot. `pnpm build` bundles the Node entry into `dist/server.js` and the migrate entry
# into `dist/migrate.js` (apps/web/scripts/build-server.mjs) — every dependency is inside the
# bundle, so the runtime stage carries no node_modules at all: Node, the two bundles, the built UI,
# the drizzle SQL and the Guide's content.
#
#   docker run IMAGE                  → web    (API + UI + /ws on :3001)
#   docker run IMAGE worker           → jobs, cron and agent runs
#   docker run IMAGE all              → both in one process (small installs)
#   docker run --entrypoint node IMAGE dist/migrate.js   → the migrate one-shot
#
# Runs with a read-only root filesystem (Kubernetes `readOnlyRootFilesystem`, AWS ECS Fargate
# `readonlyRootFilesystem`): the app writes nothing outside /tmp, a declared VOLUME.

# 26.15.1 or later: CVE-2026-143945 (JSON.parse memory corruption) affects 26.x up to 26.15.0.
ARG NODE_VERSION=26.15.1
# The AWS RDS global CA bundle (docs/DEPLOY.md, "TLS to Postgres"). Bump both together when AWS
# rotates it: download into an empty directory, `shasum -a 256 global-bundle.pem`.
ARG RDS_CA_BUNDLE_URL=https://truststore.pki.rds.amazonaws.com/global/global-bundle.pem
ARG RDS_CA_BUNDLE_SHA256=90a6f1a7978a1b1b096dca6c57511ca48d3b8cf052f8e704baf358f34ea2f21b

# ---------------------------------------------------------------------------------------- build
FROM node:${NODE_VERSION}-bookworm-slim AS build
WORKDIR /repo
ENV PNPM_HOME=/pnpm PATH=/pnpm:$PATH CI=true

# The manifests first, so a source-only change reuses the dependency layer.
COPY package.json pnpm-lock.yaml pnpm-workspace.yaml .npmrc* ./
# Node 26 ships no corepack: npm installs exactly the pnpm that `packageManager` names.
RUN npm install -g "$(node -p "require('./package.json').packageManager")"
COPY apps/web/package.json apps/web/
COPY apps/cli/package.json apps/cli/
COPY apps/evals/package.json apps/evals/
COPY packages/shared/package.json packages/shared/
RUN --mount=type=cache,id=pnpm,target=/pnpm/store \
    pnpm install --frozen-lockfile --filter @rocketpod/web...

COPY . .
ARG RELEASE_VERSION=dev
RUN pnpm --filter @rocketpod/web build

# -------------------------------------------------------------------------------------- runtime
# Alpine: the bundles are pure JavaScript (no native addons), so musl is fine. npm, npx, corepack
# and yarn are removed — the image runs `node` and nothing else installs anything.
FROM node:${NODE_VERSION}-alpine AS runtime
ARG RDS_CA_BUNDLE_URL
ARG RDS_CA_BUNDLE_SHA256
# apk upgrade: Alpine security fixes published since the node image was built (openssl, zlib
# and the rest), so a release clears ECR's high and critical findings (weekly check, A.8.8).
RUN apk upgrade --no-cache \
 && rm -rf /usr/local/lib/node_modules /usr/local/bin/npm /usr/local/bin/npx \
      /usr/local/bin/corepack /usr/local/bin/yarn /usr/local/bin/yarnpkg /opt/yarn-*
# `DATABASE_SSL=verify-full` against RDS / Aurora verifies the server with this bundle. Harmless
# anywhere else: NODE_EXTRA_CA_CERTS only ADDS trust anchors to Node's own, it replaces none.
ADD --checksum=sha256:${RDS_CA_BUNDLE_SHA256} --chmod=0644 ${RDS_CA_BUNDLE_URL} \
    /etc/ssl/certs/rds-global-bundle.pem
ENV NODE_EXTRA_CA_CERTS=/etc/ssl/certs/rds-global-bundle.pem
# /tmp stays writable under a read-only root: Fargate (and Docker) mount a fresh volume at a declared
# VOLUME, root-owned unless the image directory says otherwise — so the `node` user owns it.
RUN chown node:node /tmp && chmod 1777 /tmp
VOLUME ["/tmp"]
WORKDIR /app
ENV NODE_ENV=production \
    PORT=3001 \
    MIGRATIONS_DIR=/app/migrations
ARG RELEASE_VERSION=dev
ENV RELEASE_VERSION=${RELEASE_VERSION}

COPY --from=build --chown=node:node /repo/apps/web/dist/server.js /repo/apps/web/dist/migrate.js ./dist/
COPY --from=build --chown=node:node /repo/apps/web/dist/ui ./dist/ui
COPY --from=build --chown=node:node /repo/apps/web/migrations ./migrations
# The Guide's pages, images and committed vectors: read by the reader routes and chunked into
# `guide_chunks` at boot (`src/node/guide-content.ts` resolves `content/guide` under WORKDIR).
COPY --from=build --chown=node:node /repo/apps/web/content/guide ./content/guide

# The `node` user (uid 1000) from the base image; the app writes nothing to its filesystem but /tmp.
USER node
EXPOSE 3001
HEALTHCHECK --interval=15s --timeout=3s --start-period=20s --retries=3 \
  CMD ["node", "-e", "fetch('http://127.0.0.1:'+(process.env.PORT||3001)+'/healthz').then(r=>process.exit(r.ok?0:1),()=>process.exit(1))"]

ENTRYPOINT ["node", "dist/server.js"]
CMD ["web"]
