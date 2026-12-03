# An S3 server for the offline test (Docker Hub no longer publishes MinIO images)
FROM python:3.12.16-slim-bookworm
RUN pip install --no-cache-dir "moto[server] == 5.2.6"
EXPOSE 5000
ENTRYPOINT ["moto_server", "-H", "0.0.0.0", "-p", "5000"]
