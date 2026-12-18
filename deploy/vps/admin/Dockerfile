FROM golang:1.24-alpine3.22 AS gateway-builder
RUN apk add --no-cache build-base
WORKDIR /src
COPY gateway/go.mod ./
RUN go mod download
COPY gateway/main.go gateway/main_test.go ./
RUN go mod tidy && CGO_ENABLED=1 go build -trimpath -ldflags="-s -w" -o /out/pncam-gateway .

FROM python:3.13-alpine3.22
RUN apk add --no-cache libgcc
ENV PYTHONDONTWRITEBYTECODE=1 PYTHONUNBUFFERED=1
WORKDIR /app
COPY --from=gateway-builder /out/pncam-gateway /app/pncam-gateway
COPY server.py autoscaler.py healthcheck.py index.html ./
RUN pip install --no-cache-dir websockets==15.0.1 \
    && addgroup -S app && adduser -S -G app app \
    && mkdir -p /data /data-vpn \
    && chown -R app:app /app /data /data-vpn
USER app
EXPOSE 8081 8082
CMD ["python", "/app/server.py"]
