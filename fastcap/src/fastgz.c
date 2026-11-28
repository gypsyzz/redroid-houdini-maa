/*
 * fastgz: fetch one frame from the fastcap server and print it as a gzip stream, compressed on several threads.
 *
 * MAA's RawWithGzip screenshot command is "screencap | gzip -1". The device's single-threaded gzip costs 16-70 ms
 * per frame depending on how busy the screen is. This program replaces "capture.sh | gzip -1": it reads the frame
 * straight from the server's socket, cuts it into one piece per thread, deflates the pieces in parallel and joins
 * them into one ordinary gzip member. Every piece but the last ends on a sync flush, which is byte aligned and not
 * final, so the joined pieces are one valid deflate stream (pigz -i does the same) and any inflater reads it.
 *
 * The deflate is Intel's ISA-L (igzip), whose level 2 gives the size of zlib's level 1 for a fifth of the CPU time:
 * on a 3.7 MB game frame 6 ms of CPU instead of 30 ms.
 *
 * It prints nothing unless the whole frame arrived and was compressed, and exits non-zero otherwise, so the caller
 * can fall back to the slow path:
 *     fastgz 2>/dev/null || (sh capture.sh 2>/dev/null || screencap) | gzip -1
 *
 * Usage: fastgz [-f FILE] [-t THREADS] [-v] [SOCKET]
 *   -f FILE      compress FILE instead of asking the server (for tests; skips the frame size check)
 *   -t THREADS   number of pieces and threads, 1 to 8 (default: 2, or 1 on a single-core machine)
 *   -v           print to stderr how long each step took
 *
 * Built statically with the host's gcc and glibc and an ISA-L built from source (see fastcap.sh), so it needs none
 * of Android's libraries.
 */

#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>
#include <crc.h>
#include <igzip_lib.h>

#define DEFAULT_SOCKET "/data/local/tmp/fastcap/sock"
#define MAX_THREADS 8
/* A game frame took 5.9 ms on one thread, 3.2 ms on two and 2.6 ms on four, for 5.9, 6.2 and 7.3 ms of CPU. */
#define DEFAULT_THREADS 2
/* Level 2 was as fast as level 1 and 3% smaller; level 3 took more than twice the time for no gain in size. */
#define COMPRESSION_LEVEL 2
#define LEVEL_BUFFER_BYTES ISAL_DEF_LVL2_DEFAULT
#define MIN_PIECE_BYTES (256u * 1024)
#define MAX_FRAME_BYTES (256u * 1024 * 1024)
#define FIRST_BUFFER_BYTES (8u * 1024 * 1024)
/* A 720p frame is 3.7 MB. */
#define PREFAULT_BYTES (4u * 1024 * 1024)

struct piece {
    const unsigned char *input;
    size_t input_size;
    int last;
    unsigned char *output;
    size_t output_size;
    int ok;
};

struct checksum {
    const unsigned char *data;
    size_t size;
    uint32_t crc;
};

static double now_ms(void) {
    struct timespec time;
    clock_gettime(CLOCK_MONOTONIC, &time);
    return time.tv_sec * 1000.0 + time.tv_nsec / 1000000.0;
}

static void *compress_piece(void *argument) {
    struct piece *piece = argument;
    struct isal_zstream stream;

    /* Random bytes grow by a few bytes per 64 KB; this leaves far more room, and running out fails the piece. */
    size_t capacity = piece->input_size + piece->input_size / 8 + 65536;
    piece->output = malloc(capacity);
    void *level_buffer = malloc(LEVEL_BUFFER_BYTES);
    if (piece->output == NULL || level_buffer == NULL) {
        free(level_buffer);
        return NULL;
    }

    isal_deflate_init(&stream);
    stream.level = COMPRESSION_LEVEL;
    stream.level_buf = level_buffer;
    stream.level_buf_size = LEVEL_BUFFER_BYTES;
    /* Raw deflate: the gzip header and trailer are written once, around all pieces. */
    stream.gzip_flag = IGZIP_DEFLATE;
    stream.flush = piece->last ? NO_FLUSH : SYNC_FLUSH;
    stream.end_of_stream = piece->last ? 1 : 0;
    stream.next_in = (uint8_t *) piece->input;
    stream.avail_in = (uint32_t) piece->input_size;
    stream.next_out = piece->output;
    stream.avail_out = (uint32_t) capacity;
    int result = isal_deflate(&stream);

    /* Complete means: all input taken, room to spare, and the stream ended (last piece) or flushed (the others). */
    enum isal_zstate_state done = piece->last ? ZSTATE_END : ZSTATE_NEW_HDR;
    piece->ok = result == COMP_OK && stream.avail_in == 0 && stream.avail_out > 0 && stream.internal_state.state == done;
    piece->output_size = capacity - stream.avail_out;
    free(level_buffer);
    return NULL;
}

/* The gzip trailer wants the CRC of the whole frame. At several GB/s it is cheaper to run it once over everything,
 * beside the compression, than to combine one per piece. */
static void *checksum_frame(void *argument) {
    struct checksum *checksum = argument;
    checksum->crc = crc32_gzip_refl(0, checksum->data, checksum->size);
    return NULL;
}

static unsigned char *read_all(int fd, size_t *size, double *first_byte_ms) {
    size_t capacity = FIRST_BUFFER_BYTES;
    size_t used = 0;
    unsigned char *buffer = mmap(NULL, capacity, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (buffer == MAP_FAILED) {
        return NULL;
    }
#ifdef MADV_POPULATE_WRITE
    /* The server is still capturing at this point, so back the buffer with memory now rather than fault it in page by page while the frame arrives. */
    madvise(buffer, PREFAULT_BYTES, MADV_POPULATE_WRITE);
#endif

    for (;;) {
        if (used == capacity) {
            if (capacity >= MAX_FRAME_BYTES) {
                return NULL;
            }
            unsigned char *grown = mremap(buffer, capacity, capacity * 2, MREMAP_MAYMOVE);
            if (grown == MAP_FAILED) {
                return NULL;
            }
            buffer = grown;
            capacity *= 2;
        }
        ssize_t count = read(fd, buffer + used, capacity - used);
        if (count < 0) {
            if (errno == EINTR) {
                continue;
            }
            return NULL;
        }
        if (count == 0) {
            break;
        }
        if (used == 0) {
            *first_byte_ms = now_ms();
        }
        used += (size_t) count;
    }
    *size = used;
    return buffer;
}

static int write_all(int fd, const unsigned char *data, size_t size) {
    while (size > 0) {
        ssize_t count = write(fd, data, size);
        if (count < 0) {
            if (errno == EINTR) {
                continue;
            }
            return -1;
        }
        data += count;
        size -= (size_t) count;
    }
    return 0;
}

/* screencap prints width, height, format and (since Android 9) a dataspace, each 32 bits, then 4 bytes per pixel.
 * Anything else, a truncated frame included, is refused so that the caller takes the slow path instead. */
static int frame_is_complete(const unsigned char *frame, size_t size) {
    if (size < 16) {
        return 0;
    }
    uint32_t width, height;
    memcpy(&width, frame, 4);
    memcpy(&height, frame + 4, 4);
    uint64_t pixel_bytes = (uint64_t) width * height * 4;
    return width > 0 && height > 0 && (size == pixel_bytes + 16 || size == pixel_bytes + 12);
}

static int connect_to_server(const char *path) {
    struct sockaddr_un address;
    memset(&address, 0, sizeof(address));
    address.sun_family = AF_UNIX;
    if (strlen(path) >= sizeof(address.sun_path)) {
        return -1;
    }
    strcpy(address.sun_path, path);

    int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (fd < 0) {
        return -1;
    }
    if (connect(fd, (struct sockaddr *) &address, sizeof(address)) != 0) {
        close(fd);
        return -1;
    }
    return fd;
}

int main(int argc, char **argv) {
    const char *file = NULL;
    const char *socket_path = DEFAULT_SOCKET;
    long threads = sysconf(_SC_NPROCESSORS_ONLN);
    if (threads > DEFAULT_THREADS) {
        threads = DEFAULT_THREADS;
    }
    int verbose = 0;

    int option;
    while ((option = getopt(argc, argv, "f:t:v")) != -1) {
        if (option == 'f') {
            file = optarg;
        } else if (option == 't') {
            threads = atol(optarg);
        } else if (option == 'v') {
            verbose = 1;
        } else {
            fprintf(stderr, "usage: %s [-f FILE] [-t THREADS] [-v] [SOCKET]\n", argv[0]);
            return 2;
        }
    }
    if (optind < argc) {
        socket_path = argv[optind];
    }
    if (threads < 1) {
        threads = 1;
    }
    if (threads > MAX_THREADS) {
        threads = MAX_THREADS;
    }

    double started_ms = now_ms();
    double first_byte_ms = started_ms;
    int input = file != NULL ? open(file, O_RDONLY | O_CLOEXEC) : connect_to_server(socket_path);
    if (input < 0) {
        return 1;
    }
    size_t size = 0;
    unsigned char *frame = read_all(input, &size, &first_byte_ms);
    close(input);
    double read_ms = now_ms();
    if (frame == NULL || size == 0 || (file == NULL && !frame_is_complete(frame, size))) {
        return 1;
    }

    size_t count = size / MIN_PIECE_BYTES;
    if (count < 1) {
        count = 1;
    }
    if (count > (size_t) threads) {
        count = (size_t) threads;
    }

    struct piece pieces[MAX_THREADS];
    pthread_t workers[MAX_THREADS];
    int started[MAX_THREADS];
    memset(pieces, 0, sizeof(pieces));
    memset(started, 0, sizeof(started));

    size_t piece_size = size / count;
    for (size_t i = 0; i < count; i++) {
        pieces[i].input = frame + i * piece_size;
        pieces[i].input_size = i == count - 1 ? size - i * piece_size : piece_size;
        pieces[i].last = i == count - 1;
    }

    /* The first piece runs on this thread; a piece or the checksum whose thread cannot be created does too. */
    struct checksum checksum = {frame, size, 0};
    pthread_t checksum_worker;
    int checksum_started = pthread_create(&checksum_worker, NULL, checksum_frame, &checksum) == 0;
    for (size_t i = 1; i < count; i++) {
        started[i] = pthread_create(&workers[i], NULL, compress_piece, &pieces[i]) == 0;
    }
    compress_piece(&pieces[0]);
    for (size_t i = 1; i < count; i++) {
        if (started[i]) {
            pthread_join(workers[i], NULL);
        } else {
            compress_piece(&pieces[i]);
        }
    }
    if (checksum_started) {
        pthread_join(checksum_worker, NULL);
    } else {
        checksum_frame(&checksum);
    }

    double compressed_ms = now_ms();

    uint32_t crc = checksum.crc;
    size_t output_size = 18;
    for (size_t i = 0; i < count; i++) {
        if (!pieces[i].ok) {
            return 1;
        }
        output_size += pieces[i].output_size;
    }

    /* gzip member: magic, deflate, no flags, no time, "fastest" hint, Unix. */
    static const unsigned char header[10] = {0x1f, 0x8b, 8, 0, 0, 0, 0, 0, 4, 3};
    unsigned char trailer[8];
    uint32_t length = (uint32_t) size;
    for (int i = 0; i < 4; i++) {
        trailer[i] = (unsigned char) (crc >> (8 * i));
        trailer[4 + i] = (unsigned char) (length >> (8 * i));
    }

    if (write_all(STDOUT_FILENO, header, sizeof(header)) != 0) {
        return 1;
    }
    for (size_t i = 0; i < count; i++) {
        if (write_all(STDOUT_FILENO, pieces[i].output, pieces[i].output_size) != 0) {
            return 1;
        }
    }
    if (write_all(STDOUT_FILENO, trailer, sizeof(trailer)) != 0) {
        return 1;
    }
    if (verbose) {
        fprintf(stderr, "%zu -> %zu bytes in %zu pieces: first byte after %.1f ms, rest read in %.1f ms, compressed in %.1f ms, written in %.1f ms\n",
                size, output_size, count, first_byte_ms - started_ms, read_ms - first_byte_ms, compressed_ms - read_ms, now_ms() - compressed_ms);
    }
    return 0;
}
