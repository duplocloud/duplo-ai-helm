FROM debian:trixie-slim
RUN apt-get update && apt-get install -y --no-install-recommends bubblewrap bash procps && rm -rf /var/lib/apt/lists/* && \
    groupadd -g 1001 xterm && useradd -u 1001 -g 1001 -m -s /bin/bash xterm && mkdir -p /opt
COPY probe.sh /usr/local/bin/probe
USER 1001:1001
ENTRYPOINT ["/usr/local/bin/probe"]
