# Build from the repository root:  docker build -f packages/backend/Dockerfile .
FROM node:24-slim
RUN corepack enable
WORKDIR /app

COPY package.json pnpm-lock.yaml pnpm-workspace.yaml tsconfig.base.json ./
COPY packages/core packages/core
COPY packages/backend packages/backend
RUN pnpm install --frozen-lockfile --prod --filter @dac-cloud/bankr-index-backend...

ENV NODE_ENV=production
EXPOSE 8080
# The server itself as the container's process, not behind a package manager:
# it gets the stop signal directly. It needs no write access and no privileges.
WORKDIR /app/packages/backend
USER node
CMD ["node", "--import", "tsx", "src/server.ts"]
