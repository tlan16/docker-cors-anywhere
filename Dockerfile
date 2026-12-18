FROM alpine:latest

RUN apk add --no-cache libstdc++
COPY --from=oven/bun:1.3.13-alpine /usr/local/bin/bun /usr/local/bin/bun

WORKDIR /src

COPY . .
RUN bun install --frozen-lockfile

EXPOSE 8080

CMD ["bun", "run", "start"]
