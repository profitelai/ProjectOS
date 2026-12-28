FROM python:3.13-alpine
# Off in the package we publish. install-on-nas.sh turns it on for your own NAS: the official Claude CLI from npm,
# with what Anthropic says Alpine needs
ARG WITH_CLAUDE=0
RUN if [ "$WITH_CLAUDE" = 1 ]; then \
      apk add --no-cache nodejs npm libgcc libstdc++ ripgrep \
      && npm install -g @anthropic-ai/claude-code \
      && npm cache clean --force \
      && USE_BUILTIN_RIPGREP=0 claude --version; \
    fi
ENV USE_BUILTIN_RIPGREP=0
COPY server /app/server
COPY web /app/web
USER 1000:10
EXPOSE 8765
CMD ["python3", "-B", "-u", "/app/server/web.py"]
