// What each system does in its own way.
#include "session.h"

#ifdef _WIN32

#define WIN32_LEAN_AND_MEAN
#include <windows.h>

int64_t clock_ns(void) {
    static LARGE_INTEGER rate;
    LARGE_INTEGER now;
    if (!rate.QuadPart) QueryPerformanceFrequency(&rate);
    QueryPerformanceCounter(&now);
    return now.QuadPart / rate.QuadPart * 1000000000 + now.QuadPart % rate.QuadPart * 1000000000 / rate.QuadPart;
}

size_t temporary_directory(char *path, size_t size) {
    wchar_t wide[MAX_PATH + 1];
    DWORD n = GetTempPathW(MAX_PATH + 1, wide);
    return n && n <= MAX_PATH ? (size_t)WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, wide, (int)n, path, (int)size, NULL, NULL) : 0;
}

// Only a path with a drive letter: a server's name would send it the user's login, and the library's
// own check refuses devices, which may be named within any folder.
bool plain_file(const char *path) {
    wchar_t wide[4096];
    WIN32_FILE_ATTRIBUTE_DATA info;
    char drive = path[0] | 0x20;
    if (drive < 'a' || drive > 'z' || path[1] != ':' || (path[2] != '\\' && path[2] != '/')) return false;
    if (!MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, path, -1, wide, sizeof wide / sizeof *wide)) return false;
    return GetFileAttributesExW(wide, GetFileExInfoStandard, &info) && !info.nFileSizeHigh && info.nFileSizeLow <= IMAGE_STORAGE &&
        !(info.dwFileAttributes & (FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_DEVICE));
}

#else

#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#ifdef __APPLE__
int64_t clock_ns(void) { return (int64_t)clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }

size_t temporary_directory(char *path, size_t size) {
    size_t n = confstr(_CS_DARWIN_USER_TEMP_DIR, path, size); // with the 0 at the end
    return n > 1 && n <= size ? n - 1 : 0;
}
#else
int64_t clock_ns(void) {
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return now.tv_sec * 1000000000ll + now.tv_nsec;
}

size_t temporary_directory(char *path, size_t size) {
    const char *set = getenv("TMPDIR");
    if (!set || set[0] != '/' || strlen(set) >= size) set = "/tmp";
    strcpy(path, set);
    return strlen(path);
}
#endif

bool plain_file(const char *path) {
    struct stat info;
    return !stat(path, &info) && S_ISREG(info.st_mode) && info.st_size <= IMAGE_STORAGE;
}

#endif
