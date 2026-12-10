
# syntax=docker/dockerfile:1

FROM golang:1.24-alpine AS build

WORKDIR /app

# Copy Go dependency files
COPY container_src/go.mod container_src/go.sum ./

# Download dependencies
RUN go mod download

# Copy source code
COPY container_src/*.go ./

# Build
RUN CGO_ENABLED=0 GOOS=linux go build -trimpath -ldflags="-s -w" -o /server .

FROM scratch

COPY --from=build /etc/ssl/certs/ca-certificates.crt /etc/ssl/certs/
COPY --from=build /server /server

EXPOSE 8080

CMD ["/server"]
