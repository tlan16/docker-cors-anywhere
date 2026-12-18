FROM alpine:latest

RUN apk add --no-cache libstdc++
COPY --from=oven/bun:1.3.13-alpine /usr/local/bin/bun /usr/local/bin/bun

WORKDIR /src

COPY . .
RUN bun install --frozen-lockfile

EXPOSE 8080

HEALTHCHECK --interval=2s --timeout=2s --retries=10 \
  CMD wget --quiet --tries=1 --spider "http://127.0.0.1:${PORT:-8080}/" || exit 1

CMD ["bun", "run", "start"]
