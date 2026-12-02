ARG BUILD_FROM=ghcr.io/home-assistant/base:3.24
FROM ${BUILD_FROM}

# Upgrade base packages and install runtime dependencies
RUN apk --no-cache upgrade \
    && apk add --no-cache \
      bind-tools \
      certbot \
      jq \
      openssl

# Copy add-on scripts
COPY app/*.sh /
RUN chmod a+x \
    /run.sh \
    /api_lib.sh \
    /auth_script.sh \
    /cleanup_script.sh \
    /deploy_hook.sh

CMD [ "/run.sh" ]
