FROM ubuntu:22.04

ENV DEBIAN_FRONTEND=noninteractive

# Base tools required by comet_prod_cron.sh:
# - bash (shebang)
# - curl (HTTP inspect + RPC health, if needed)
# - jq (JSON parsing)
# - xxd (hex encoding/decoding)
# - ca-certificates (HTTPS to RPC + inspect endpoints)
# - git, build-essential, pkg-config, libssl-dev (for Foundry toolchain)
RUN apt-get update && apt-get install -y --no-install-recommends \
    ca-certificates \
    curl \
    jq \
    xxd \
    bash \
    git \
    build-essential \
    pkg-config \
    libssl-dev \
    && rm -rf /var/lib/apt/lists/*

# Install Foundry (provides `cast` used by the cron script)
RUN curl -L https://foundry.paradigm.xyz | bash && \
    /root/.foundry/bin/foundryup

# Make Foundry tools available on PATH
ENV PATH="/root/.foundry/bin:${PATH}"

WORKDIR /app

# Copy only the cron script into the image; README and env examples
# are for development and are not needed at runtime.
COPY comet_prod_cron.sh /app/comet_prod_cron.sh

# Ensure cron script is executable
RUN chmod +x /app/comet_prod_cron.sh

# In production (e.g. Fly.io), all configuration is provided via env/secret
# variables, not via cronjob.env. The container runs the cron script once
# and exits after completing its scheduled JAM run.
ENTRYPOINT ["/bin/bash", "/app/comet_prod_cron.sh"]

