# 云盘助手 · 通知设置面板（sidecar）
#
# 为什么单独一个镜像：上游的 Go 二进制和前端 SPA 都是预编译产物，
# 想给面板加一个设置页又不 fork 上游，最小代价就是自带一个小服务，
# 由 nginx 以 /notify/ 反代进同一站点。
#
# 构建上下文是应用根目录（需要同时拿到 bin/ 里的两个 python 模块）：
#   docker build -f notify-admin/Dockerfile -t caiyun-notify-admin:local .
FROM python:3.12-alpine

WORKDIR /app
ENV PYTHONUNBUFFERED=1 \
    PYTHONDONTWRITEBYTECODE=1 \
    PORT=8089 \
    CAIYUN_VAR_DIR=/data \
    BACKEND_URL=http://backend-api:8080

# 只复制需要的文件，别把 .env 之类带进镜像
COPY bin/notify-config.py bin/notify_push.py ./
COPY notify-admin/app.py ./
COPY notify-admin/static ./static

EXPOSE 8089

# 健康检查用 python 自带能力，不额外装 curl
HEALTHCHECK --interval=30s --timeout=5s --start-period=10s --retries=3 \
    CMD python3 -c "import urllib.request,sys; sys.exit(0 if urllib.request.urlopen('http://127.0.0.1:8089/api/health',timeout=3).status==200 else 1)"

CMD ["python3", "app.py"]
