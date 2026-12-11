FROM node:22-bookworm-slim
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates && rm -rf /var/lib/apt/lists/*
WORKDIR /app
COPY package.json package-lock.json ./
# 不跑依赖的安装脚本；workerd 的二进制在平台对应的可选依赖包里，不需要 postinstall
RUN npm ci --omit=dev --ignore-scripts --no-audit --no-fund
COPY src ./src
COPY assets ./assets
RUN mkdir -p /data && chown node:node /data
USER node
ENV AETHER_DATA=/data PORT=8080 NODE_ENV=production
EXPOSE 8080
HEALTHCHECK --interval=30s --timeout=5s CMD node -e "fetch('http://127.0.0.1:8080/healthz').then(r=>process.exit(r.ok?0:1),()=>process.exit(1))"
CMD ["node", "src/server.js"]
