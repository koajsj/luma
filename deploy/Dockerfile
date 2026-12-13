FROM golang:1.27.3-alpine3.24 AS build
WORKDIR /src
COPY backend/go.mod backend/go.sum ./
RUN go mod download
COPY backend/cmd/ ./cmd/
COPY backend/internal/ ./internal/
RUN CGO_ENABLED=0 go build -trimpath -ldflags='-s -w' -o /luma ./cmd/luma

FROM alpine:3.24.2
RUN adduser -D -u 10001 luma && mkdir -p /app/storage && chown luma:luma /app/storage
WORKDIR /app
COPY --from=build --chown=root:root /luma /app/luma
COPY --chown=root:root backend/migrations/ /app/migrations/
# Normalize copied source permissions, then make runtime resources read-only to luma.
RUN chmod 0755 /app /app/luma \
    && find /app/migrations -type d -exec chmod 0755 {} + \
    && find /app/migrations -type f -exec chmod 0644 {} +
USER luma
# Fail the image build if the runtime user cannot read any migration.
RUN set -eu; test -x /app/luma; test -r /app/migrations/001_init.sql; \
    for file in /app/migrations/*.sql; do test -r "$file"; done
EXPOSE 8080
CMD ["/app/luma"]
