/*
 * fastcap: make Android's stock `screencap` answer from a warm process.
 *
 * Each `screencap` run spends most of its time loading and relocating a few hundred shared libraries before main()
 * starts. This library is preloaded into one long-lived `screencap` process. It takes over __libc_init, the last
 * step before main(), and waits there on a UNIX socket. For every connection it forks; the child gets the
 * connection as its stdout and continues into the unmodified main(), so the client receives exactly what
 * `screencap` would have printed, without paying for process start-up again.
 *
 * Two more things cost time once start-up is gone, and a child deals with both by standing in for write() and
 * close():
 * - `screencap` prints a frame as one write() per pixel row, 720 small writes for a 720p screen, and into a socket
 *   each of them wakes the reader. Rows headed for the client are gathered and sent in large pieces instead.
 * - The client only sees the end of the frame when the last descriptor of the connection is gone, which is when
 *   the child has finished exiting, several milliseconds after `screencap` closed its output. The connection is
 *   shut down for writing at that close instead (or at exit, if `screencap` never closes it).
 * Writes to anything else pass straight through.
 *
 * And two things a child would repeat on every request are taken away from it:
 * - To read the captured buffer it has to find the gralloc mapper and load the graphics driver, some 25 libraries.
 *   The server does that once before it accepts requests, so every child inherits the result.
 * - After the frame is delivered `screencap` would unload all of that again and run its exit handlers, about as
 *   much work as the capture itself. The child leaves with _exit() the moment the frame is complete.
 *
 * It is built on a non-Android host without libc headers: the few bionic functions used are declared by hand and
 * resolved by the device's linker (see libc_stub.c and libdl_stub.c).
 */

#define AF_UNIX 1
#define SOCK_STREAM 1
#define SOCK_CLOEXEC 02000000
#define SIGCHLD 17
#define SIG_DFL ((void (*)(int))0)
#define SIG_IGN ((void (*)(int))1)
#define RTLD_NEXT ((void *)-1L)
#define RTLD_DEFAULT ((void *)0)
#define RTLD_NOW 2
#define SOL_SOCKET 1
#define SO_SNDBUF 7
#define SHUT_WR 1

/* Rows are gathered into pieces of this size before they go to the client. */
#define PIECE_BYTES (256UL * 1024)
/* Lets a whole frame queue up without waiting for the reader, where the kernel's limit allows it. */
#define SEND_BUFFER_BYTES (8 * 1024 * 1024)

struct sockaddr_un {
    unsigned short sun_family;
    char sun_path[108];
};

/* struct stat as the x86_64 kernel and bionic lay it out; only the first two fields are read. */
struct file_identity {
    unsigned long device;
    unsigned long inode;
    unsigned long rest[16];
};

extern int socket(int domain, int type, int protocol);
extern int bind(int fd, const void *address, unsigned int length);
extern int connect(int fd, const void *address, unsigned int length);
extern int listen(int fd, int backlog);
extern int accept(int fd, void *address, unsigned int *length);
extern int fork(void);
extern int dup2(int old_fd, int new_fd);
extern int close(int fd);
extern int unlink(const char *path);
extern char *getenv(const char *name);
extern void (*signal(int number, void (*handler)(int)))(int);
extern void _exit(int status) __attribute__((noreturn));
extern void *dlsym(void *handle, const char *symbol);
extern void *dlopen(const char *name, int flags);
extern int fstat(int fd, struct file_identity *identity);
extern int setsockopt(int fd, int level, int option, const void *value, unsigned int length);
extern int shutdown(int fd, int how);
extern void *memcpy(void *target, const void *source, unsigned long length);
extern int __cxa_atexit(void (*handler)(void *), void *argument, void *dso_handle);

typedef void (*libc_init_fn)(void *raw_args, void (*onexit)(void), int (*slingshot)(int, char **, char **), const void *structors);

/* bionic's own write() and close(), looked up on first use because this library defines both names itself. */
static long (*real_write)(int fd, const void *data, unsigned long size);
static int (*real_close)(int fd);

/* Set only in a forked child: which socket is the client, and the rows gathered for it so far.
 * Only screencap's main thread writes to the client, so none of this is locked. */
static int collecting;
static unsigned long client_device;
static unsigned long client_inode;
static int client_fd = -1;
static char piece[PIECE_BYTES];
static unsigned long piece_bytes;
static unsigned long frame_bytes;

/* screencap writes to a dup() of its stdout, so recognise the client by the socket itself, not by the number.
 * The number that matched is remembered until it is closed, which saves a system call per row. */
static int is_client(int fd)
{
    struct file_identity identity;

    if (fd == client_fd) {
        return 1;
    }
    if (fstat(fd, &identity) == 0 && identity.device == client_device && identity.inode == client_inode) {
        client_fd = fd;
        return 1;
    }
    return 0;
}

static int send_piece(int fd)
{
    unsigned long sent = 0;

    while (sent < piece_bytes) {
        long count = real_write(fd, piece + sent, piece_bytes - sent);
        if (count <= 0) {
            piece_bytes = 0;
            return 0;
        }
        sent += (unsigned long)count;
    }
    piece_bytes = 0;
    return 1;
}

/* The frame is complete: send what is left and tell the client so, without waiting for this process to end. */
static void finish_frame(int fd)
{
    send_piece(fd);
    shutdown(fd, SHUT_WR);
    collecting = 0;
}

__attribute__((visibility("default")))
long write(int fd, const void *data, unsigned long size)
{
    if (real_write == 0) {
        real_write = (long (*)(int, const void *, unsigned long))dlsym(RTLD_NEXT, "write");
    }
    if (!collecting || !is_client(fd)) {
        return real_write(fd, data, size);
    }

    const char *bytes = (const char *)data;
    unsigned long left = size;
    while (left > 0) {
        unsigned long room = PIECE_BYTES - piece_bytes;
        unsigned long take = left < room ? left : room;

        memcpy(piece + piece_bytes, bytes, take);
        piece_bytes += take;
        frame_bytes += take;
        bytes += take;
        left -= take;
        if (piece_bytes == PIECE_BYTES && !send_piece(fd)) {
            collecting = 0;
            return -1;
        }
    }
    return (long)size;
}

/* The fortified spelling of write(), which the compiler picks when it knows the size of the source object. */
__attribute__((visibility("default")))
long __write_chk(int fd, const void *data, unsigned long size, unsigned long data_size)
{
    (void)data_size;
    return write(fd, data, size);
}

__attribute__((visibility("default")))
int close(int fd)
{
    if (real_close == 0) {
        real_close = (int (*)(int))dlsym(RTLD_NEXT, "close");
    }
    /* A descriptor of the client that goes away before anything was written is not the end of the frame. */
    if (collecting && frame_bytes > 0 && is_client(fd)) {
        finish_frame(fd);
        /* Nothing screencap does after this is of use to anyone: it would unload the graphics driver and run its
         * exit handlers. The kernel releases the buffer and the binder connection just as well. */
        _exit(0);
    }
    if (fd == client_fd) {
        client_fd = -1;
    }
    return real_close(fd);
}

/* Backstop for a screencap that exits without closing its output: stdout is still the client. */
static void finish_frame_at_exit(void *unused)
{
    (void)unused;
    if (collecting) {
        finish_frame(1);
    }
}

static void start_collecting(int connection)
{
    struct file_identity identity;
    int send_buffer = SEND_BUFFER_BYTES;

    setsockopt(connection, SOL_SOCKET, SO_SNDBUF, &send_buffer, sizeof(send_buffer));
    if (fstat(connection, &identity) != 0) {
        return;
    }
    client_device = identity.device;
    client_inode = identity.inode;
    client_fd = -1;
    piece_bytes = 0;
    frame_bytes = 0;
    collecting = 1;
    __cxa_atexit(finish_frame_at_exit, 0, 0);
}

/* Do once, in the server, what every child would otherwise do before it can read the captured buffer. Each step is
 * optional: a name that another Android image does not have is skipped, and the children do that part themselves
 * as before. Nothing here opens the GPU device, so the children share no graphics state with each other. */
static void prepare_capture(void)
{
    /* Vendor libraries live in their own linker namespace, so they are loaded through libvndksupport, the way the
     * system does it, and the children's own requests for them then find them already there. The mapper and the
     * gralloc module are named for this image (Redroid 13 with a virtio GPU); the driver is a symlink to Mesa's
     * 35 MB libgallium_dri.so. */
    static const char *const libraries[] = {
        "/vendor/lib64/hw/android.hardware.graphics.mapper@2.0-impl-2.1.so",
        "/vendor/lib64/hw/gralloc.gbm.so",
        "/vendor/lib64/libglapi.so.0",
        "/vendor/lib64/dri/virtio_gpu_dri.so",
    };
    void *(*load)(const char *, int) = (void *(*)(const char *, int))dlsym(RTLD_DEFAULT, "android_load_sphal_library");
    if (load == 0) {
        void *support = dlopen("libvndksupport.so", RTLD_NOW);
        if (support != 0) {
            load = (void *(*)(const char *, int))dlsym(support, "android_load_sphal_library");
        }
    }
    if (load != 0) {
        for (unsigned int i = 0; i < sizeof(libraries) / sizeof(libraries[0]); i++) {
            load(libraries[i], RTLD_NOW);
        }
    }

    /* libui's android::Singleton<android::GraphicBufferMapper>::getInstance(). Creating the mapper asks
     * hwservicemanager which implementation to use and loads it; a child would do the same on its first buffer. */
    void *(*mapper)(void) = (void *(*)(void))dlsym(RTLD_DEFAULT, "_ZN7android9SingletonINS_19GraphicBufferMapperEE11getInstanceEv");
    if (mapper != 0) {
        mapper();
    }
}

/* Returns only in a forked child, whose stdout is the client's connection. */
static void serve(const char *path)
{
    struct sockaddr_un address;
    unsigned int i;

    address.sun_family = AF_UNIX;
    for (i = 0; i < sizeof(address.sun_path) - 1 && path[i] != '\0'; i++) {
        address.sun_path[i] = path[i];
    }
    address.sun_path[i] = '\0';

    /* One server per socket: if something already answers there, leave it in charge. */
    int probe = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (probe >= 0) {
        if (connect(probe, &address, sizeof(address)) == 0) {
            _exit(0);
        }
        close(probe);
    }

    int server = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (server < 0) {
        _exit(1);
    }
    unlink(path);
    if (bind(server, &address, sizeof(address)) != 0 || listen(server, 8) != 0) {
        _exit(1);
    }

    /* After listen(), so that a client arriving meanwhile waits for the first accept() instead of finding no
     * server and starting a second one. */
    prepare_capture();

    /* Children are never waited for; let the kernel reap them. */
    signal(SIGCHLD, SIG_IGN);

    for (;;) {
        int connection = accept(server, 0, 0);
        if (connection < 0) {
            continue;
        }
        int pid = fork();
        if (pid == 0) {
            signal(SIGCHLD, SIG_DFL);
            dup2(connection, 1);
            close(connection);
            close(server);
            /* Only now: closing a descriptor of the client after this point ends the frame. */
            start_collecting(1);
            return;
        }
        close(connection);
    }
}

__attribute__((visibility("default"), noreturn))
void __libc_init(void *raw_args, void (*onexit)(void), int (*slingshot)(int, char **, char **), const void *structors)
{
    libc_init_fn real_libc_init = (libc_init_fn)dlsym(RTLD_NEXT, "__libc_init");
    const char *path = getenv("FASTCAP_SOCKET");

    /* Without the variable this is an ordinary screencap run. */
    if (path != 0 && path[0] != '\0') {
        serve(path);
    }
    real_libc_init(raw_args, onexit, slingshot, structors);
    __builtin_unreachable();
}
