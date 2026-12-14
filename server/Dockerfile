FROM python:3.12-alpine

WORKDIR /app
COPY library_server.py /app/library_server.py

EXPOSE 8093
ENTRYPOINT ["python3", "/app/library_server.py"]
CMD ["serve", "--config", "/config/server.json"]
