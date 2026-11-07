# Backup CronJob image: official mongo 8.0.34 (Ubuntu 24.04) with the Ubuntu security updates. The CronJob runs
# mongodump directly as uid 1001, and the entrypoint calls gosu only when it starts as root, so gosu goes. js-yaml is
# only read for a --config file, which nothing here passes.
FROM docker.io/library/mongo:8.0.34@sha256:b9924c330a8bbc5800fe9c69f04a84e221eca7b28fd049a0354147d9908fa142
RUN apt-get update -qq && apt-get upgrade -y -qq && rm -rf /var/lib/apt/lists/* /usr/local/bin/gosu /opt/js-yaml /js-yaml.js
