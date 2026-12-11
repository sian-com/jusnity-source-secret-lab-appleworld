FROM python:3.12-slim

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    LAB_DB_PATH=/data/lab_ops.db \
    LAB_PUBLIC_DIR=/data/public

RUN groupadd -r appuser && useradd -r -g appuser -s /usr/sbin/nologin appuser \
    && mkdir -p /data/public && chown -R appuser:appuser /data

WORKDIR /app
COPY server.py keyadmin.py deploy_client.py ./

USER appuser
EXPOSE 8000
CMD ["python3", "server.py"]
