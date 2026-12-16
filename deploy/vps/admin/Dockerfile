FROM python:3.13-alpine
ENV PYTHONDONTWRITEBYTECODE=1 PYTHONUNBUFFERED=1
WORKDIR /app
COPY server.py gateway.py autoscaler.py healthcheck.py index.html ./
RUN pip install --no-cache-dir websockets==15.0.1 \
    && addgroup -S app && adduser -S -G app app \
    && mkdir -p /data /data-vpn \
    && chown -R app:app /app /data /data-vpn
USER app
EXPOSE 8081 8082
CMD ["python", "/app/server.py"]
