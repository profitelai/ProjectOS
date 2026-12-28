FROM python:3.13-alpine
COPY server /app/server
COPY web /app/web
USER 1000:10
EXPOSE 8765
CMD ["python3", "-B", "-u", "/app/server/web.py"]
