# Backup CronJob image: official mongo 8.0.40 (Ubuntu 24.04) with the Ubuntu security updates. The CronJob runs
# mongodump directly as uid 1001, and the entrypoint calls gosu only when it starts as root, so gosu goes. js-yaml is
# only read for a --config file, which nothing here passes.
# The CronJob never starts mongod, so the base's GLIBC_TUNABLES=glibc.pthread.rseq=0 stays. mongod 8.0.21+ refuses to
# start with it on kernels 6.19 to 7.0.13 (SERVER-121912), so a server on this image needs rseq=1.
FROM docker.io/library/mongo:8.0.40@sha256:409c6c0c62512e19f2b24460e17d5114ed147d555ef4b782d72c902cb816c81c
RUN apt-get update -qq && apt-get upgrade -y -qq && rm -rf /var/lib/apt/lists/* /usr/local/bin/gosu /opt/js-yaml /js-yaml.js
