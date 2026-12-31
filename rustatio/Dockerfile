ARG UPSTREAM_IMAGE=ghcr.io/takitsu21/rustatio:2.21.0@sha256:2d4b13d24c809dc16748c6b1d9619844cd31be1f9b9e63043cdc642422dc281e

FROM ${UPSTREAM_IMAGE}

ARG UPSTREAM_IMAGE
ARG BUILD_ARCH=unknown
ARG BUILD_VERSION=unknown

RUN apt-get update \
    && apt-get install -y --no-install-recommends curl jq nginx \
    && rm -rf /var/lib/apt/lists/*

COPY ingress-nginx.conf /etc/nginx/nginx.conf
COPY ha-entrypoint.sh /ha-entrypoint.sh

RUN nginx -t \
    && chmod +x /ha-entrypoint.sh \
    && printf '%s\n' "${BUILD_VERSION}" > /ha-app-version \
    && printf '%s\n' "${UPSTREAM_IMAGE}" > /ha-upstream-image

LABEL \
  io.hass.name="Rustatio" \
  io.hass.description="Run Rustatio in Home Assistant with Ingress and read-only watch-folder access" \
  io.hass.type="app" \
  io.hass.version="${BUILD_VERSION}" \
  io.hass.arch="${BUILD_ARCH}" \
  io.hass.url="https://github.com/r-jean-pierre/home-assistant-rustatio-app" \
  org.opencontainers.image.source="https://github.com/r-jean-pierre/home-assistant-rustatio-app" \
  org.opencontainers.image.licenses="MIT"

HEALTHCHECK --interval=30s --timeout=10s --start-period=30s --retries=3 \
  CMD test -s /run/nginx.pid && kill -0 "$(cat /run/nginx.pid)" \
    && curl -fsS --connect-timeout 2 --max-time 5 http://127.0.0.1:8080/health >/dev/null || exit 1

ENTRYPOINT ["/ha-entrypoint.sh"]
CMD ["/app/rustatio-server"]
