# Bitnami MongoDB server 7.0.14 (Debian 12) with libbrotli1 patched for CVE-2026-111497.
FROM quay.io/duplocloud/mongodb:7.0.14-debian-12-r3@sha256:21e8f8baa43295512d23e5a6ef463d85ea4fda757ccd05f7afea9ef6f7375485
USER root
RUN apt-get update -qq && apt-get install -y --only-upgrade libbrotli1 && rm -rf /var/lib/apt/lists/* /var/cache/apt/*
USER 1001
