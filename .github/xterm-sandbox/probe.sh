#!/bin/bash
# Runs the xterm server's bwrap command line (src/terminal.js) with bash -c in place of bash -i, as the pod's user.
# $1: "fresh" mounts a new /proc like the server does; "bind" binds the container's /proc instead.
# A second process outside the sandbox carries a marker in its environment. The sandbox reports whether any
# /proc/<pid>/environ it can see exposes that marker.
set -u
mode="${1:-fresh}"
marker=xterm-sandbox-leak-marker
mkdir -p /work/home/user
echo "UID_MAP $(tr -s ' ' < /proc/self/uid_map | tr '\n' ';')"
env SECRET_MARKER="$marker" sh -c 'sleep 600; : '"$marker-argv" &
victim=$!
sleep 1
if tr '\0' '\n' < "/proc/$victim/environ" 2>/dev/null | grep -q "$marker"; then
  echo "OUTSIDE marker readable at /proc/$victim/environ"
else
  echo "OUTSIDE marker not readable"
fi
proc=(--proc /proc)
[[ "$mode" == bind ]] && proc=(--ro-bind /proc /proc)
bwrap --tmpfs /tmp --die-with-parent \
  --ro-bind /usr /usr --ro-bind /etc /etc --ro-bind /bin /bin --ro-bind /opt /opt --ro-bind /lib /lib \
  --ro-bind-try /lib64 /lib64 "${proc[@]}" --dev-bind /dev /dev \
  --bind /work/home/user /home/user --share-net --unshare-pid --chdir /home/user \
  bash -c 'echo "SANDBOX_OK uid=$(id -u) pids_visible=$(ls -d /proc/[0-9]* | wc -l)"
           hits=$(for f in /proc/[0-9]*/environ; do tr "\0" "\n" < "$f" 2>/dev/null | grep -q '"$marker"' && echo "$f"; done)
           if [ -n "$hits" ]; then echo "LEAK marker readable inside the sandbox at" $hits; else echo "NO_LEAK"; fi
           pat="'"${marker%-marker}"'-""marker-argv"
           args=$(for f in /proc/[0-9]*/cmdline; do tr "\0" " " < "$f" 2>/dev/null | grep -q "$pat" && echo "$f"; done)
           if [ -n "$args" ]; then echo "ARGV_VISIBLE another process command line is readable at" $args; else echo "ARGV_HIDDEN"; fi'
echo "BWRAP_EXIT=$?"
kill "$victim" 2>/dev/null
exit 0
