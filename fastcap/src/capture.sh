#!/system/bin/sh
# Runs on the Android device. Prints one raw screenshot on stdout, in exactly the format of `screencap`.
#
# The warm server (libfastcap.so inside a long-lived screencap process) answers in about a third of the time. When it
# is not running, for example after the container restarted, this request is answered by a normal screencap and the
# server is started for the next one.

DIR=/data/local/tmp/fastcap

if nc -U "$DIR/sock" 2>/dev/null; then
    exit 0
fi

setsid sh -c "FASTCAP_SOCKET=$DIR/sock LD_PRELOAD=$DIR/libfastcap.so exec screencap" </dev/null >/dev/null 2>&1 &
exec screencap
