FROM nginxinc/nginx-unprivileged:1.27-alpine

COPY nginx/nginx.conf /etc/nginx/conf.d/default.conf
COPY --chmod=755 nginx/docker-entrypoint-trust.sh /docker-entrypoint.d/15-caiyun-trusted-proxies.sh
COPY --chown=nginx:nginx frontend /usr/share/nginx/html

EXPOSE 8080

CMD ["nginx", "-g", "daemon off;"]
