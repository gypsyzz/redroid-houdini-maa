# Redroid 13 (x86_64) as published by codysk, pinned by digest so that a rebuild starts from the same system.
FROM ghcr.io/codysk/redroid:13_ndk@sha256:cf9ea7e5a4f7dfbba6e433382abc18ca1e5a0555bea24e579d0ff5117e461d79

# Intel houdini with the patched lib64/libhoudini.so, the linker-configuration fix and this repository's houdini.rc.
# build.sh prepares the system/ folder; the downloaded files themselves are not part of this repository.
COPY system/ /system/
