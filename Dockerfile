FROM python:3.11-slim-bookworm

ARG APP_VERSION=1.8.5
LABEL org.opencontainers.image.title="Aliyun Guard" \
      org.opencontainers.image.version="${APP_VERSION}" \
      org.opencontainers.image.source="https://github.com/Felix666-ship-It/aliyun-guard"

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    TZ=Asia/Shanghai \
    ALIYUN_GUARD_CONTAINER=1 \
    ALIYUN_GUARD_CONTAINER_WEB_PORT=8765 \
    ALIYUN_GUARD_CONFIG=/data/config.json \
    ALIYUN_GUARD_STATE=/data/state.json \
    ALIYUN_GUARD_LOCK=/data/cycle.lock \
    ALIYUN_GUARD_LOG_DIR=/data/logs

RUN apt-get update \
    && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
        ca-certificates \
        tini \
        tzdata \
    && rm -rf /var/lib/apt/lists/*

COPY requirements.txt /tmp/requirements.txt
RUN python -m pip install --no-cache-dir --disable-pip-version-check \
        -r /tmp/requirements.txt \
    && rm -f /tmp/requirements.txt

WORKDIR /opt/aliyun-guard
COPY src/aliyun_guard.py src/manager.py src/telegram_proxy.py src/telegram_control.py ./
COPY src/backup_manager.py src/s3_backup.py src/watchdog.py ./
COPY src/web_actions.py src/web_panel.py src/web_panel.html ./
COPY src/web_panel_cdt.html src/web_panel_cdt.css src/web_panel_cdt.js ./
COPY src/cdt_engine.py src/cdt_panel.py src/cdt_actions.py src/cdt_bot.py ./
COPY src/aliyun_rpc.py src/ddns.py src/notify_templates.py src/cdt_menu.py ./
COPY version.json ./version.json
COPY docker/entrypoint.sh /usr/local/bin/aliyun-guard-container

RUN chmod 700 /usr/local/bin/aliyun-guard-container \
    && mkdir -p /data/logs /opt/aliyun-guard/bin \
    && chmod 700 /data /data/logs /opt/aliyun-guard /opt/aliyun-guard/bin \
    && python -m py_compile \
        aliyun_guard.py manager.py telegram_proxy.py telegram_control.py backup_manager.py s3_backup.py watchdog.py web_actions.py web_panel.py cdt_engine.py cdt_panel.py cdt_actions.py cdt_bot.py aliyun_rpc.py ddns.py notify_templates.py cdt_menu.py

VOLUME ["/data", "/opt/aliyun-guard/bin"]
EXPOSE 8765
STOPSIGNAL SIGTERM

ENTRYPOINT ["/usr/bin/tini", "--", "/usr/local/bin/aliyun-guard-container"]
CMD ["daemon"]
