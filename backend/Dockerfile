FROM debian:bookworm-slim

RUN apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates tzdata wget \
    && rm -rf /var/lib/apt/lists/* \
    && groupadd --system app \
    && useradd --system --gid app --create-home app
WORKDIR /app
COPY --chown=app:app caiyun-linux /usr/local/bin/caiyun
RUN chmod 0755 /usr/local/bin/caiyun

ENV LOG_FILE_PATH="" \
    LOG_JSON_FORMAT="true" \
    RATE_LIMIT_BACKEND="redis" \
    WS_EVENT_CHANNEL="caiyun:ws:events" \
    WS_MESSAGE_TTL="24h" \
    WS_ACK_TIMEOUT="5s" \
    WS_MAX_RETRIES="3" \
    TZ=Asia/Shanghai

USER app
EXPOSE 8080 8081
ENTRYPOINT ["caiyun"]
CMD ["api"]
