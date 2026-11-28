/* Link-time stand-in for bionic's libc.so. Only the symbol names matter; the device's linker binds the real ones. */
void socket(void) {}
void bind(void) {}
void connect(void) {}
void listen(void) {}
void accept(void) {}
void fork(void) {}
void dup2(void) {}
void close(void) {}
void unlink(void) {}
void getenv(void) {}
void signal(void) {}
void _exit(void) {}
void fstat(void) {}
void setsockopt(void) {}
void shutdown(void) {}
void memcpy(void) {}
void __cxa_atexit(void) {}
