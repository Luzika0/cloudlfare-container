FROM golang:1.24-alpine3.22 AS go-builder
RUN apk add --no-cache build-base

WORKDIR /src/gateway
COPY gateway/go.mod gateway/go.sum ./
RUN go mod download
COPY gateway/main.go gateway/metrics.go ./
RUN CGO_ENABLED=1 go build -trimpath -ldflags="-s -w" -o /out/pncam-gateway .

WORKDIR /src/api
COPY api/go.mod api/go.sum ./
RUN go mod download
COPY api/main.go api/mutations.go api/service_auth.go api/customer_routes.go ./
RUN CGO_ENABLED=1 go build -trimpath -ldflags="-s -w" -o /out/pncam-admin-api .

FROM python:3.13-alpine3.22
RUN apk add --no-cache libgcc \
    && pip install --no-cache-dir websockets==15.0.1
ENV PYTHONDONTWRITEBYTECODE=1 PYTHONUNBUFFERED=1
WORKDIR /app
COPY --from=go-builder /out/pncam-gateway /app/pncam-gateway
COPY --from=go-builder /out/pncam-admin-api /app/pncam-admin-api
COPY autoscaler.py healthcheck.py supervisor.py index.html ./
RUN addgroup -S app && adduser -S -G app app \
    && mkdir -p /data /data-vpn \
    && chown -R app:app /app /data /data-vpn
USER app
EXPOSE 8081 8082
CMD ["python", "/app/supervisor.py"]
