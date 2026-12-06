ARG BUILD_FROM=ghcr.io/home-assistant/base:3.24
FROM ${BUILD_FROM}

# Upgrade base packages and install runtime dependencies
RUN apk --no-cache upgrade \
    && apk add --no-cache \
      bind-tools \
      certbot \
      jq \
      openssl \
      py3-paho-mqtt

# Copy add-on scripts and MQTT bridge
COPY app/*.sh app/*.py /
RUN chmod a+x \
    /run.sh \
    /api_lib.sh \
    /auth_script.sh \
    /cleanup_script.sh \
    /deploy_hook.sh \
    /state_lib.sh \
    /mqtt_bridge.py

CMD [ "/run.sh" ]
