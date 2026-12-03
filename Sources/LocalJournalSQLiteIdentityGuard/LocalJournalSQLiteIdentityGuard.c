#include "LocalJournalSQLiteIdentityGuard.h"

#include <errno.h>
#include <fcntl.h>
#include <mach/mach.h>
#include <stdatomic.h>
#include <stddef.h>
#include <stdio.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/event.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <unistd.h>

typedef struct LJIdentity {
    dev_t device;
    ino_t inode;
    struct timespec birthtime;
    uint32_t generation;
    mode_t mode;
    nlink_t linkCount;
    uid_t owner;
} LJIdentity;

typedef struct LJAnchor {
    int descriptor;
    int parentDescriptor;
    char *component;
    char *rootPath;
    LJIdentity identity;
    LJSQLiteIdentityGuardResult failure;
} LJAnchor;

typedef struct LJGuardedFile {
    sqlite3_file base;
    sqlite3_file *real;
    struct LJSQLiteIdentityGuard *guard;
    int controlledKind;
} LJGuardedFile;

enum {
    LJSQLiteSHMRegionBytes = 32 * 1024
};

struct LJSQLiteIdentityGuard {
    sqlite3_vfs vfs;
    sqlite3_vfs *parentVFS;
    char *parentVFSName;
    char *vfsName;
    char *mainPath;
    char *walPath;
    char *shmPath;
    void *shmReferenceMapping;
    size_t shmReferenceLength;
    sqlite3_file *shmKeeperFile;
    sqlite3_filename shmKeeperFilename;
    int shmKeeperMapped;
    int shmKeeperCleanupFailed;
    LJAnchor anchors[8];
    int anchorCount;
    int eventQueue;
    atomic_int lastResult;
    atomic_int mainOpenCount;
    atomic_int walOpenCount;
    atomic_int mainShmMapCount;
    atomic_int unexpectedDeleteCount;
    atomic_int activeHandleCount;
    atomic_int postSyncMutationTarget;
    atomic_int postCloseMutationTarget;
};

enum {
    LJControlledNone = 0,
    LJControlledMain = 1,
    LJControlledWAL = 2
};

static sqlite3_io_methods LJGuardedIOMethods;

static size_t ljAlignedFileOffset(void) {
    const size_t alignment = _Alignof(max_align_t);
    return (sizeof(LJGuardedFile) + alignment - 1) & ~(alignment - 1);
}

static LJIdentity ljIdentity(struct stat value) {
    LJIdentity result;
    result.device = value.st_dev;
    result.inode = value.st_ino;
    result.birthtime = value.st_birthtimespec;
    result.generation = value.st_gen;
    result.mode = value.st_mode;
    result.linkCount = value.st_nlink;
    result.owner = value.st_uid;
    return result;
}

static int ljIdentityEqual(LJIdentity first, LJIdentity second) {
    return first.device == second.device
        && first.inode == second.inode
        && first.birthtime.tv_sec == second.birthtime.tv_sec
        && first.birthtime.tv_nsec == second.birthtime.tv_nsec
        && first.generation == second.generation
        && first.mode == second.mode
        && first.linkCount == second.linkCount
        && first.owner == second.owner;
}

static LJSQLiteIdentityGuardResult ljPoison(
    LJSQLiteIdentityGuard *guard,
    LJSQLiteIdentityGuardResult result
) {
    if (guard == NULL) {
        return LJSQLiteIdentityGuardResultInvalidArgument;
    }
    if (result == LJSQLiteIdentityGuardResultOK) {
        return (LJSQLiteIdentityGuardResult)atomic_load(
            &guard->lastResult
        );
    }
    int expected = LJSQLiteIdentityGuardResultOK;
    (void)atomic_compare_exchange_strong(
        &guard->lastResult,
        &expected,
        (int)result
    );
    return expected == LJSQLiteIdentityGuardResultOK
        ? result
        : (LJSQLiteIdentityGuardResult)expected;
}

static LJSQLiteIdentityGuardResult ljLastResult(
    LJSQLiteIdentityGuard *guard
) {
    return (LJSQLiteIdentityGuardResult)atomic_load(&guard->lastResult);
}

static int ljSafeDirectory(struct stat value) {
    return S_ISDIR(value.st_mode)
        && value.st_uid == geteuid()
        && (value.st_mode & 0777) == 0700;
}

static int ljSafeFile(struct stat value) {
    return S_ISREG(value.st_mode)
        && value.st_uid == geteuid()
        && value.st_nlink == 1;
}

static LJSQLiteIdentityGuardResult ljOpenRootAnchor(
    LJAnchor *anchor,
    const char *path
) {
    struct stat before;
    struct stat after;
    if (lstat(path, &before) != 0 || !ljSafeDirectory(before)) {
        return LJSQLiteIdentityGuardResultUnsafeDirectory;
    }
    int descriptor = open(
        path,
        O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
    );
    if (descriptor < 0
        || fstat(descriptor, &after) != 0
        || !ljSafeDirectory(after)
        || !ljIdentityEqual(ljIdentity(before), ljIdentity(after))) {
        if (descriptor >= 0) {
            close(descriptor);
        }
        return LJSQLiteIdentityGuardResultUnsafeDirectory;
    }
    anchor->descriptor = descriptor;
    anchor->parentDescriptor = -1;
    anchor->component = NULL;
    anchor->rootPath = strdup(path);
    anchor->identity = ljIdentity(after);
    anchor->failure = LJSQLiteIdentityGuardResultUnsafeDirectory;
    if (anchor->rootPath == NULL) {
        close(descriptor);
        anchor->descriptor = -1;
        return LJSQLiteIdentityGuardResultInvalidArgument;
    }
    return LJSQLiteIdentityGuardResultOK;
}

static LJSQLiteIdentityGuardResult ljOpenChildAnchor(
    LJAnchor *anchor,
    int parentDescriptor,
    const char *component,
    int isDirectory,
    LJSQLiteIdentityGuardResult failure
) {
    struct stat before;
    struct stat after;
    if (fstatat(
            parentDescriptor,
            component,
            &before,
            AT_SYMLINK_NOFOLLOW
        ) != 0) {
        return failure;
    }
    int safeBefore = isDirectory
        ? ljSafeDirectory(before)
        : ljSafeFile(before);
    if (!safeBefore) {
        return failure;
    }
    int flags = O_RDONLY | O_CLOEXEC | O_NOFOLLOW;
    if (isDirectory) {
        flags |= O_DIRECTORY;
    } else {
        flags |= O_NONBLOCK;
    }
    int descriptor = openat(parentDescriptor, component, flags);
    if (descriptor < 0 || fstat(descriptor, &after) != 0) {
        if (descriptor >= 0) {
            close(descriptor);
        }
        return failure;
    }
    int safeAfter = isDirectory
        ? ljSafeDirectory(after)
        : ljSafeFile(after);
    if (!safeAfter
        || !ljIdentityEqual(ljIdentity(before), ljIdentity(after))) {
        close(descriptor);
        return failure;
    }
    anchor->descriptor = descriptor;
    anchor->parentDescriptor = parentDescriptor;
    anchor->component = strdup(component);
    anchor->rootPath = NULL;
    anchor->identity = ljIdentity(after);
    anchor->failure = failure;
    if (anchor->component == NULL) {
        close(descriptor);
        anchor->descriptor = -1;
        return LJSQLiteIdentityGuardResultInvalidArgument;
    }
    return LJSQLiteIdentityGuardResultOK;
}

static LJSQLiteIdentityGuardResult ljValidateAnchor(LJAnchor *anchor) {
    struct stat descriptorValue;
    struct stat namespaceValue;
    if (fstat(anchor->descriptor, &descriptorValue) != 0) {
        return anchor->failure;
    }
    if (anchor->parentDescriptor >= 0) {
        if (fstatat(
                anchor->parentDescriptor,
                anchor->component,
                &namespaceValue,
                AT_SYMLINK_NOFOLLOW
            ) != 0) {
            return anchor->failure;
        }
    } else if (lstat(anchor->rootPath, &namespaceValue) != 0) {
        return anchor->failure;
    }
    if (!ljIdentityEqual(anchor->identity, ljIdentity(descriptorValue))
        || !ljIdentityEqual(anchor->identity, ljIdentity(namespaceValue))) {
        return anchor->failure;
    }
    return LJSQLiteIdentityGuardResultOK;
}

static LJSQLiteIdentityGuardResult ljCaptureAuthenticatedSHMExtent(
    LJSQLiteIdentityGuard *guard
) {
    if (guard == NULL || guard->anchorCount <= 7) {
        return LJSQLiteIdentityGuardResultUnsafeSHM;
    }
    LJAnchor *anchor = &guard->anchors[7];
    struct stat information;
    if (fstat(anchor->descriptor, &information) != 0
        || !ljSafeFile(information)
        || !ljIdentityEqual(anchor->identity, ljIdentity(information))
        || information.st_size <= 0
        || (uint64_t)information.st_size > SIZE_MAX
        || (uint64_t)information.st_size % LJSQLiteSHMRegionBytes != 0) {
        return LJSQLiteIdentityGuardResultUnsafeSHM;
    }
    guard->shmReferenceLength = (size_t)information.st_size;
    return LJSQLiteIdentityGuardResultOK;
}

static LJSQLiteIdentityGuardResult ljMapAuthenticatedSHMReference(
    LJSQLiteIdentityGuard *guard
) {
    if (guard == NULL
        || guard->anchorCount <= 7
        || guard->shmReferenceLength == 0
        || guard->shmReferenceMapping != NULL) {
        return LJSQLiteIdentityGuardResultUnsafeSHM;
    }
    LJAnchor *anchor = &guard->anchors[7];
    struct stat before;
    struct stat after;
    if (fstat(anchor->descriptor, &before) != 0
        || !ljSafeFile(before)
        || !ljIdentityEqual(anchor->identity, ljIdentity(before))
        || before.st_size < 0
        || (size_t)before.st_size != guard->shmReferenceLength) {
        return LJSQLiteIdentityGuardResultUnsafeSHM;
    }
    size_t length = guard->shmReferenceLength;
    void *mapping = mmap(
        NULL,
        length,
        PROT_READ,
        MAP_SHARED,
        anchor->descriptor,
        0
    );
    if (mapping == MAP_FAILED) {
        return LJSQLiteIdentityGuardResultUnsafeSHM;
    }
    guard->shmReferenceMapping = mapping;
    if (fstat(anchor->descriptor, &after) != 0
        || !ljSafeFile(after)
        || !ljIdentityEqual(anchor->identity, ljIdentity(after))
        || after.st_size < 0
        || (size_t)after.st_size != length) {
        return LJSQLiteIdentityGuardResultUnsafeSHM;
    }
    return LJSQLiteIdentityGuardResultOK;
}

static LJSQLiteIdentityGuardResult ljDrainEvents(
    LJSQLiteIdentityGuard *guard
) {
    struct kevent events[16];
    struct timespec timeout = {0, 0};
    int count;
    do {
        count = kevent(
            guard->eventQueue,
            NULL,
            0,
            events,
            16,
            &timeout
        );
    } while (count < 0 && errno == EINTR);
    if (count < 0) {
        return LJSQLiteIdentityGuardResultNamespaceChanged;
    }
    LJSQLiteIdentityGuardResult directoryFailure =
        LJSQLiteIdentityGuardResultOK;
    for (int eventIndex = 0; eventIndex < count; eventIndex += 1) {
        int matched = 0;
        for (int anchorIndex = 0;
             anchorIndex < guard->anchorCount;
             anchorIndex += 1) {
            if (events[eventIndex].ident
                != (uintptr_t)guard->anchors[anchorIndex].descriptor) {
                continue;
            }
            matched = 1;
            LJSQLiteIdentityGuardResult failure =
                guard->anchors[anchorIndex].failure;
            if (anchorIndex >= 5) {
                return failure;
            }
            directoryFailure = failure;
            break;
        }
        if (!matched) {
            return LJSQLiteIdentityGuardResultNamespaceChanged;
        }
    }
    if (directoryFailure != LJSQLiteIdentityGuardResultOK) {
        return directoryFailure;
    }
    return LJSQLiteIdentityGuardResultOK;
}

static LJSQLiteIdentityGuardResult ljValidateInternal(
    LJSQLiteIdentityGuard *guard,
    int requireSQLiteObservations
) {
    if (guard == NULL) {
        return LJSQLiteIdentityGuardResultInvalidArgument;
    }
    LJSQLiteIdentityGuardResult firstFailure = ljLastResult(guard);
    if (firstFailure != LJSQLiteIdentityGuardResultOK) {
        return firstFailure;
    }
    if (sqlite3_vfs_find(guard->parentVFSName) != guard->parentVFS) {
        return ljPoison(
            guard,
            LJSQLiteIdentityGuardResultParentVFSChanged
        );
    }
    for (int index = 0; index < guard->anchorCount; index += 1) {
        LJSQLiteIdentityGuardResult result =
            ljValidateAnchor(&guard->anchors[index]);
        if (result != LJSQLiteIdentityGuardResultOK) {
            return ljPoison(guard, result);
        }
    }
    LJSQLiteIdentityGuardResult eventResult = ljDrainEvents(guard);
    if (eventResult != LJSQLiteIdentityGuardResultOK) {
        return ljPoison(guard, eventResult);
    }
    if (atomic_load(&guard->unexpectedDeleteCount) != 0) {
        return ljPoison(
            guard,
            LJSQLiteIdentityGuardResultUnexpectedDelete
        );
    }
    if (requireSQLiteObservations
        && (atomic_load(&guard->mainOpenCount) != 1
            || atomic_load(&guard->walOpenCount) != 1
            || atomic_load(&guard->mainShmMapCount) < 1)) {
        return ljPoison(
            guard,
            LJSQLiteIdentityGuardResultObservationMissing
        );
    }
    return LJSQLiteIdentityGuardResultOK;
}

static int ljControlledKind(
    LJSQLiteIdentityGuard *guard,
    const char *path,
    int flags
) {
    if (path == NULL) {
        return LJControlledNone;
    }
    if ((flags & SQLITE_OPEN_MAIN_DB) != 0
        && strcmp(path, guard->mainPath) == 0) {
        return LJControlledMain;
    }
    if ((flags & SQLITE_OPEN_WAL) != 0
        && strcmp(path, guard->walPath) == 0) {
        return LJControlledWAL;
    }
    return LJControlledNone;
}

static void ljCloseRejectedReal(
    LJSQLiteIdentityGuard *guard,
    sqlite3_file *real
) {
    if (real == NULL || real->pMethods == NULL) {
        return;
    }
    if (real->pMethods->xClose == NULL
        || real->pMethods->xClose(real) != SQLITE_OK) {
        atomic_fetch_add(&guard->activeHandleCount, 1);
        ljPoison(
            guard,
            LJSQLiteIdentityGuardResultRegistrationFailed
        );
    }
}

static void ljPerformMutationForTesting(
    LJSQLiteIdentityGuard *guard,
    int target
);

static int ljGuardedClose(sqlite3_file *file) {
    LJGuardedFile *guarded = (LJGuardedFile *)file;
    LJSQLiteIdentityGuardResult preflight =
        guarded->controlledKind == LJControlledNone
            ? LJSQLiteIdentityGuardResultOK
            : ljValidateInternal(guarded->guard, 0);
    int result = guarded->real->pMethods->xClose(guarded->real);
    if (result == SQLITE_OK) {
        atomic_fetch_sub(&guarded->guard->activeHandleCount, 1);
        guarded->base.pMethods = NULL;
        if (guarded->controlledKind != LJControlledNone) {
            ljPerformMutationForTesting(
                guarded->guard,
                atomic_exchange(
                    &guarded->guard->postCloseMutationTarget,
                    LJSQLiteIdentityGuardPostSyncMutationNone
                )
            );
        }
    } else {
        ljPoison(
            guarded->guard,
            LJSQLiteIdentityGuardResultRegistrationFailed
        );
    }
    if (guarded->controlledKind != LJControlledNone) {
        (void)preflight;
        (void)ljValidateInternal(guarded->guard, 0);
    }
    return result;
}

static int ljGuardedRead(
    sqlite3_file *file,
    void *buffer,
    int amount,
    sqlite3_int64 offset
) {
    LJGuardedFile *guarded = (LJGuardedFile *)file;
    if (guarded->controlledKind != LJControlledNone
        && ljValidateInternal(guarded->guard, 0)
            != LJSQLiteIdentityGuardResultOK) {
        return SQLITE_IOERR_READ;
    }
    int result = guarded->real->pMethods->xRead(
        guarded->real, buffer, amount, offset
    );
    LJSQLiteIdentityGuardResult postflight =
        guarded->controlledKind == LJControlledNone
            ? LJSQLiteIdentityGuardResultOK
            : ljValidateInternal(guarded->guard, 0);
    if (result == SQLITE_OK
        && postflight != LJSQLiteIdentityGuardResultOK) {
        return SQLITE_IOERR_READ;
    }
    return result;
}

static void ljPerformMutationForTesting(
    LJSQLiteIdentityGuard *guard,
    int target
) {
    int anchorIndex;
    switch (target) {
        case LJSQLiteIdentityGuardPostSyncMutationMain:
            anchorIndex = 5;
            break;
        case LJSQLiteIdentityGuardPostSyncMutationWAL:
            anchorIndex = 6;
            break;
        case LJSQLiteIdentityGuardPostSyncMutationSHM:
            anchorIndex = 7;
            break;
        case LJSQLiteIdentityGuardPostSyncMutationManaged:
            anchorIndex = 4;
            break;
        case LJSQLiteIdentityGuardPostSyncMutationRun:
            anchorIndex = 3;
            break;
        default:
            return;
    }
    if (anchorIndex >= guard->anchorCount) {
        ljPoison(guard, LJSQLiteIdentityGuardResultNamespaceChanged);
        return;
    }
    LJAnchor *anchor = &guard->anchors[anchorIndex];
    if (anchor->parentDescriptor < 0 || anchor->component == NULL) {
        ljPoison(guard, LJSQLiteIdentityGuardResultNamespaceChanged);
        return;
    }
    char temporary[128];
    snprintf(
        temporary,
        sizeof(temporary),
        ".lj-post-sync-%d-%d",
        getpid(),
        anchorIndex
    );
    if (target == LJSQLiteIdentityGuardPostSyncMutationSHM) {
        // Inject a synthetic post-sync unsafe-SHM observation without
        // mutating the live Darwin vnode, which can poison SQLite's shared
        // pShmNode. This seam tests propagation, not actual mutation/ABA.
        (void)ljPoison(guard, anchor->failure);
        return;
    }
    if (renameat(
            anchor->parentDescriptor,
            anchor->component,
            anchor->parentDescriptor,
            temporary
        ) != 0) {
        ljPoison(guard, anchor->failure);
        return;
    }
    if (renameat(
            anchor->parentDescriptor,
            temporary,
            anchor->parentDescriptor,
            anchor->component
        ) != 0) {
        ljPoison(guard, anchor->failure);
    }
}

static int ljGuardedWrite(
    sqlite3_file *file,
    const void *buffer,
    int amount,
    sqlite3_int64 offset
) {
    LJGuardedFile *guarded = (LJGuardedFile *)file;
    if (guarded->controlledKind != LJControlledNone
        && ljValidateInternal(guarded->guard, 0)
            != LJSQLiteIdentityGuardResultOK) {
        return SQLITE_IOERR_WRITE;
    }
    int result = guarded->real->pMethods->xWrite(
        guarded->real, buffer, amount, offset
    );
    LJSQLiteIdentityGuardResult postflight =
        guarded->controlledKind == LJControlledNone
            ? LJSQLiteIdentityGuardResultOK
            : ljValidateInternal(guarded->guard, 0);
    if (result == SQLITE_OK
        && postflight != LJSQLiteIdentityGuardResultOK) {
        return SQLITE_IOERR_WRITE;
    }
    return result;
}

static int ljGuardedTruncate(sqlite3_file *file, sqlite3_int64 size) {
    LJGuardedFile *guarded = (LJGuardedFile *)file;
    if (guarded->controlledKind != LJControlledNone
        && ljValidateInternal(guarded->guard, 0)
            != LJSQLiteIdentityGuardResultOK) {
        return SQLITE_IOERR_TRUNCATE;
    }
    int result = guarded->real->pMethods->xTruncate(
        guarded->real, size
    );
    LJSQLiteIdentityGuardResult postflight =
        guarded->controlledKind == LJControlledNone
            ? LJSQLiteIdentityGuardResultOK
            : ljValidateInternal(guarded->guard, 0);
    if (result == SQLITE_OK
        && postflight != LJSQLiteIdentityGuardResultOK) {
        return SQLITE_IOERR_TRUNCATE;
    }
    return result;
}

static int ljGuardedSync(sqlite3_file *file, int flags) {
    LJGuardedFile *guarded = (LJGuardedFile *)file;
    if (guarded->controlledKind != LJControlledNone
        && ljValidateInternal(guarded->guard, 0)
            != LJSQLiteIdentityGuardResultOK) {
        return SQLITE_IOERR_FSYNC;
    }
    int result = guarded->real->pMethods->xSync(
        guarded->real, flags
    );
    if (result == SQLITE_OK
        && guarded->controlledKind != LJControlledNone) {
        ljPerformMutationForTesting(
            guarded->guard,
            atomic_exchange(
                &guarded->guard->postSyncMutationTarget,
                LJSQLiteIdentityGuardPostSyncMutationNone
            )
        );
    }
    LJSQLiteIdentityGuardResult postflight =
        guarded->controlledKind == LJControlledNone
            ? LJSQLiteIdentityGuardResultOK
            : ljValidateInternal(guarded->guard, 0);
    if (result == SQLITE_OK
        && postflight != LJSQLiteIdentityGuardResultOK) {
        return SQLITE_IOERR_FSYNC;
    }
    return result;
}

static int ljGuardedFileSize(sqlite3_file *file, sqlite3_int64 *size) {
    LJGuardedFile *guarded = (LJGuardedFile *)file;
    if (guarded->controlledKind != LJControlledNone
        && ljValidateInternal(guarded->guard, 0)
            != LJSQLiteIdentityGuardResultOK) {
        return SQLITE_IOERR_FSTAT;
    }
    int result = guarded->real->pMethods->xFileSize(
        guarded->real, size
    );
    LJSQLiteIdentityGuardResult postflight =
        guarded->controlledKind == LJControlledNone
            ? LJSQLiteIdentityGuardResultOK
            : ljValidateInternal(guarded->guard, 0);
    if (result == SQLITE_OK
        && postflight != LJSQLiteIdentityGuardResultOK) {
        return SQLITE_IOERR_FSTAT;
    }
    return result;
}

static int ljGuardedLock(sqlite3_file *file, int lock) {
    LJGuardedFile *guarded = (LJGuardedFile *)file;
    if (guarded->controlledKind != LJControlledNone
        && ljValidateInternal(guarded->guard, 0)
            != LJSQLiteIdentityGuardResultOK) {
        return SQLITE_IOERR_LOCK;
    }
    int result = guarded->real->pMethods->xLock(guarded->real, lock);
    LJSQLiteIdentityGuardResult postflight =
        guarded->controlledKind == LJControlledNone
            ? LJSQLiteIdentityGuardResultOK
            : ljValidateInternal(guarded->guard, 0);
    if (result == SQLITE_OK
        && postflight != LJSQLiteIdentityGuardResultOK) {
        return SQLITE_IOERR_LOCK;
    }
    return result;
}

static int ljGuardedUnlock(sqlite3_file *file, int lock) {
    LJGuardedFile *guarded = (LJGuardedFile *)file;
    LJSQLiteIdentityGuardResult preflight =
        guarded->controlledKind == LJControlledNone
            ? LJSQLiteIdentityGuardResultOK
            : ljValidateInternal(guarded->guard, 0);
    // Releasing an already-held lock is cleanup, not new authority work.
    // Delegate even after poison so an indeterminate connection cannot leave
    // the active fixture database permanently locked. The guard's monotonic
    // final-safety result retains the poison; this callback returns only the
    // parent release result.
    int result = guarded->real->pMethods->xUnlock(
        guarded->real, lock
    );
    if (guarded->controlledKind != LJControlledNone) {
        (void)preflight;
        (void)ljValidateInternal(guarded->guard, 0);
    }
    return result;
}

static int ljGuardedCheckReservedLock(sqlite3_file *file, int *resultOut) {
    LJGuardedFile *guarded = (LJGuardedFile *)file;
    if (guarded->controlledKind != LJControlledNone
        && ljValidateInternal(guarded->guard, 0)
            != LJSQLiteIdentityGuardResultOK) {
        return SQLITE_IOERR_CHECKRESERVEDLOCK;
    }
    int result = guarded->real->pMethods->xCheckReservedLock(
        guarded->real, resultOut
    );
    LJSQLiteIdentityGuardResult postflight =
        guarded->controlledKind == LJControlledNone
            ? LJSQLiteIdentityGuardResultOK
            : ljValidateInternal(guarded->guard, 0);
    if (result == SQLITE_OK
        && postflight != LJSQLiteIdentityGuardResultOK) {
        return SQLITE_IOERR_CHECKRESERVEDLOCK;
    }
    return result;
}

static int ljGuardedFileControl(
    sqlite3_file *file,
    int operation,
    void *argument
) {
    LJGuardedFile *guarded = (LJGuardedFile *)file;
    if (operation == SQLITE_FCNTL_SET_LOCKPROXYFILE
        || operation == SQLITE_FCNTL_NULL_IO) {
        return SQLITE_NOTFOUND;
    }
    if (guarded->controlledKind != LJControlledNone
        && ljValidateInternal(guarded->guard, 0)
            != LJSQLiteIdentityGuardResultOK) {
        return SQLITE_IOERR;
    }
    int result = guarded->real->pMethods->xFileControl(
        guarded->real, operation, argument
    );
    LJSQLiteIdentityGuardResult postflight =
        guarded->controlledKind == LJControlledNone
            ? LJSQLiteIdentityGuardResultOK
            : ljValidateInternal(guarded->guard, 0);
    if (result == SQLITE_OK
        && postflight != LJSQLiteIdentityGuardResultOK) {
        return SQLITE_IOERR;
    }
    return result;
}

static int ljGuardedSectorSize(sqlite3_file *file) {
    LJGuardedFile *guarded = (LJGuardedFile *)file;
    return guarded->real->pMethods->xSectorSize(guarded->real);
}

static int ljGuardedDeviceCharacteristics(sqlite3_file *file) {
    LJGuardedFile *guarded = (LJGuardedFile *)file;
    return guarded->real->pMethods->xDeviceCharacteristics(guarded->real);
}

typedef struct LJVMObjectPoint {
    vm_object_id_t objectID;
    uint64_t objectOffset;
} LJVMObjectPoint;

typedef struct LJVMObjectPage {
    vm_object_id_t objectID;
    uint64_t firstOffset;
    uint64_t lastOffset;
} LJVMObjectPage;

static int ljVMObjectPointAtAddress(
    const void *pointer,
    LJVMObjectPoint *pointOut
) {
    if (pointer == NULL || pointOut == NULL) {
        return 0;
    }
    vm_address_t query = (vm_address_t)(uintptr_t)pointer;
    natural_t depth = 0;
    for (int attempt = 0; attempt < 64; attempt += 1) {
        vm_address_t regionAddress = query;
        vm_size_t regionSize = 0;
        vm_region_submap_info_data_64_t information;
        memset(&information, 0, sizeof(information));
        mach_msg_type_number_t informationCount =
            VM_REGION_SUBMAP_INFO_COUNT_64;
        kern_return_t result = vm_region_recurse_64(
            mach_task_self(),
            &regionAddress,
            &regionSize,
            &depth,
            (vm_region_recurse_info_t)&information,
            &informationCount
        );
        if (result != KERN_SUCCESS
            || informationCount < VM_REGION_SUBMAP_INFO_V2_COUNT_64
            || regionSize == 0
            || regionAddress > query
            || query - regionAddress >= regionSize) {
            return 0;
        }
        if (information.is_submap) {
            if (depth == UINT32_MAX) {
                return 0;
            }
            depth += 1;
            continue;
        }
        uint64_t delta = (uint64_t)(query - regionAddress);
        if (information.object_id_full == 0
            || (uint64_t)information.offset > UINT64_MAX - delta) {
            return 0;
        }
        pointOut->objectID = information.object_id_full;
        pointOut->objectOffset =
            (uint64_t)information.offset + delta;
        return 1;
    }
    return 0;
}

static int ljVMObjectPageAtAddress(
    const void *pointer,
    size_t length,
    LJVMObjectPage *pageOut
) {
    if (pointer == NULL || pageOut == NULL || length == 0) {
        return 0;
    }
    uintptr_t firstAddress = (uintptr_t)pointer;
    if (firstAddress > UINTPTR_MAX - (length - 1)) {
        return 0;
    }
    LJVMObjectPoint first;
    LJVMObjectPoint last;
    if (!ljVMObjectPointAtAddress(pointer, &first)
        || !ljVMObjectPointAtAddress(
            (const void *)(firstAddress + length - 1),
            &last
        )
        || first.objectID != last.objectID
        || first.objectOffset > UINT64_MAX - (length - 1)
        || last.objectOffset != first.objectOffset + (length - 1)) {
        return 0;
    }
    pageOut->objectID = first.objectID;
    pageOut->firstOffset = first.objectOffset;
    pageOut->lastOffset = last.objectOffset;
    return 1;
}

static int ljSHMMappingMatchesAnchor(
    LJSQLiteIdentityGuard *guard,
    const void *parentMapping,
    int page,
    int pageSize
) {
    if (guard == NULL
        || parentMapping == NULL
        || page < 0
        || pageSize <= 0
        || guard->anchorCount <= 7) {
        return 0;
    }
    uint64_t unsignedPage = (uint64_t)page;
    uint64_t unsignedPageSize = (uint64_t)pageSize;
    if (unsignedPage != 0
        && unsignedPageSize > UINT64_MAX / unsignedPage) {
        return 0;
    }
    uint64_t fileOffset = unsignedPage * unsignedPageSize;
    if (fileOffset > UINT64_MAX - unsignedPageSize) {
        return 0;
    }
    uint64_t endOffset = fileOffset + unsignedPageSize;
    if (fileOffset > SIZE_MAX || endOffset > SIZE_MAX) {
        return 0;
    }
    long systemPageSize = sysconf(_SC_PAGESIZE);
    if (systemPageSize <= 0
        || fileOffset % (uint64_t)systemPageSize != 0) {
        return 0;
    }
    LJAnchor *shmAnchor = &guard->anchors[7];
    struct stat shmInformation;
    if (fstat(shmAnchor->descriptor, &shmInformation) != 0
        || !ljSafeFile(shmInformation)
        || !ljIdentityEqual(
            shmAnchor->identity,
            ljIdentity(shmInformation)
        )
        || shmInformation.st_size < 0
        || (uint64_t)shmInformation.st_size
            != (uint64_t)guard->shmReferenceLength
        || (uint64_t)shmInformation.st_size < endOffset
        || guard->shmReferenceMapping == NULL
        || guard->shmReferenceLength < (size_t)endOffset) {
        return 0;
    }
    uintptr_t referenceAddress =
        (uintptr_t)guard->shmReferenceMapping;
    if (referenceAddress > UINTPTR_MAX - (size_t)fileOffset) {
        return 0;
    }
    const void *referencePageAddress =
        (const void *)(referenceAddress + (size_t)fileOffset);
    LJVMObjectPage parentBefore;
    if (!ljVMObjectPageAtAddress(
            parentMapping,
            (size_t)pageSize,
            &parentBefore
        )) {
        return 0;
    }
    LJVMObjectPage anchorPage;
    LJVMObjectPage parentAfter;
    int exact = ljVMObjectPageAtAddress(
            referencePageAddress,
            (size_t)pageSize,
            &anchorPage
        )
        && ljVMObjectPageAtAddress(
            parentMapping,
            (size_t)pageSize,
            &parentAfter
        )
        && parentBefore.objectID == parentAfter.objectID
        && parentBefore.firstOffset == parentAfter.firstOffset
        && parentBefore.lastOffset == parentAfter.lastOffset
        && parentBefore.objectID == anchorPage.objectID
        && parentBefore.firstOffset == anchorPage.firstOffset
        && parentBefore.lastOffset == anchorPage.lastOffset
        && parentBefore.firstOffset == fileOffset
        && parentBefore.lastOffset == endOffset - 1;
    return exact;
}

static int ljSHMRequestedRangeIsPrewarmed(
    LJSQLiteIdentityGuard *guard,
    int page,
    int pageSize
) {
    if (guard == NULL || page < 0 || pageSize <= 0) {
        return 0;
    }
    uint64_t unsignedPage = (uint64_t)page;
    uint64_t unsignedPageSize = (uint64_t)pageSize;
    if (unsignedPage != 0
        && unsignedPageSize > UINT64_MAX / unsignedPage) {
        return 0;
    }
    uint64_t fileOffset = unsignedPage * unsignedPageSize;
    return fileOffset <= UINT64_MAX - unsignedPageSize
        && fileOffset + unsignedPageSize
            <= (uint64_t)guard->shmReferenceLength;
}

static int ljCloseParentSHMKeeper(LJSQLiteIdentityGuard *guard) {
    if (guard == NULL) {
        return SQLITE_OK;
    }
    if (guard->shmKeeperFile == NULL) {
        sqlite3_free_filename(guard->shmKeeperFilename);
        guard->shmKeeperFilename = NULL;
        return SQLITE_OK;
    }
    if (guard->shmKeeperCleanupFailed) {
        return SQLITE_IOERR_CLOSE;
    }
    sqlite3_file *keeper = guard->shmKeeperFile;
    if (guard->shmKeeperMapped) {
        if (keeper->pMethods == NULL
            || keeper->pMethods->xShmUnmap == NULL
            || keeper->pMethods->xShmUnmap(keeper, 0) != SQLITE_OK) {
            guard->shmKeeperCleanupFailed = 1;
            return SQLITE_IOERR_SHMOPEN;
        }
        guard->shmKeeperMapped = 0;
    }
    if (keeper->pMethods == NULL
        || keeper->pMethods->xClose == NULL
        || keeper->pMethods->xClose(keeper) != SQLITE_OK) {
        guard->shmKeeperCleanupFailed = 1;
        return SQLITE_IOERR_CLOSE;
    }
    free(keeper);
    guard->shmKeeperFile = NULL;
    sqlite3_free_filename(guard->shmKeeperFilename);
    guard->shmKeeperFilename = NULL;
    return SQLITE_OK;
}

static LJSQLiteIdentityGuardResult ljWarmAuthenticatedParentSHM(
    LJSQLiteIdentityGuard *guard
) {
    if (guard == NULL
        || guard->mainPath == NULL
        || guard->shmReferenceLength == 0
        || guard->shmReferenceLength % LJSQLiteSHMRegionBytes != 0
        || guard->shmReferenceLength / LJSQLiteSHMRegionBytes > INT32_MAX) {
        return LJSQLiteIdentityGuardResultUnsafeSHM;
    }
    struct stat fileStateBefore[3];
    for (int index = 0; index < guard->anchorCount; index += 1) {
        LJSQLiteIdentityGuardResult validation =
            ljValidateAnchor(&guard->anchors[index]);
        if (validation != LJSQLiteIdentityGuardResultOK) {
            return validation;
        }
        if (index >= 5
            && (fstat(
                    guard->anchors[index].descriptor,
                    &fileStateBefore[index - 5]
                ) != 0
                || !ljIdentityEqual(
                    guard->anchors[index].identity,
                    ljIdentity(fileStateBefore[index - 5])
                ))) {
            return guard->anchors[index].failure;
        }
    }
    sqlite3_file *keeper = calloc(
        1,
        (size_t)guard->parentVFS->szOsFile
    );
    if (keeper == NULL) {
        return LJSQLiteIdentityGuardResultInvalidArgument;
    }
    // Direct VFS xOpen still requires SQLite's extended filename backing.
    // A raw C string can spuriously reject SQLITE_OPEN_NOFOLLOW because the
    // Unix VFS is permitted to inspect filename metadata past the first NUL.
    // Retain this valid sqlite3_filename until the parent xClose succeeds.
    sqlite3_filename filename = sqlite3_create_filename(
        guard->mainPath,
        "",
        guard->walPath,
        0,
        NULL
    );
    if (filename == NULL) {
        free(keeper);
        return LJSQLiteIdentityGuardResultInvalidArgument;
    }
    guard->shmKeeperFile = keeper;
    guard->shmKeeperFilename = filename;
    int outputFlags = 0;
    int openResult = guard->parentVFS->xOpen(
        guard->parentVFS,
        filename,
        keeper,
        SQLITE_OPEN_READWRITE | SQLITE_OPEN_MAIN_DB | SQLITE_OPEN_NOFOLLOW,
        &outputFlags
    );
    if (openResult != SQLITE_OK) {
        if (keeper->pMethods != NULL) {
            if (keeper->pMethods->xClose == NULL
                || keeper->pMethods->xClose(keeper) != SQLITE_OK) {
                guard->shmKeeperCleanupFailed = 1;
                return LJSQLiteIdentityGuardResultRegistrationFailed;
            }
        }
        free(keeper);
        guard->shmKeeperFile = NULL;
        sqlite3_free_filename(filename);
        guard->shmKeeperFilename = NULL;
        return LJSQLiteIdentityGuardResultUnsafeMain;
    }
    if (keeper->pMethods == NULL
        || keeper->pMethods->iVersion < 2
        || keeper->pMethods->xClose == NULL
        || keeper->pMethods->xFileControl == NULL
        || keeper->pMethods->xShmMap == NULL
        || keeper->pMethods->xShmUnmap == NULL) {
        return LJSQLiteIdentityGuardResultParentVFSChanged;
    }
    if ((outputFlags & SQLITE_OPEN_READWRITE) == 0
        || (outputFlags & SQLITE_OPEN_READONLY) != 0
        || (outputFlags & SQLITE_OPEN_NOFOLLOW) == 0) {
        return LJSQLiteIdentityGuardResultUnsafeMain;
    }
    int moved = 1;
    int movedResult = keeper->pMethods->xFileControl(
        keeper,
        SQLITE_FCNTL_HAS_MOVED,
        &moved
    );
    if (movedResult != SQLITE_OK
        || moved != 0) {
        return LJSQLiteIdentityGuardResultUnsafeMain;
    }
    for (int index = 0; index < guard->anchorCount; index += 1) {
        LJSQLiteIdentityGuardResult validation =
            ljValidateAnchor(&guard->anchors[index]);
        if (validation != LJSQLiteIdentityGuardResultOK) {
            return validation;
        }
    }
    size_t regionCount =
        guard->shmReferenceLength / LJSQLiteSHMRegionBytes;
    void volatile *mapping = NULL;
    // The first Unix-VFS SHM attach requires extend=1 even when the required
    // task-owned sidecar and every requested byte already exist. This may
    // initialize volatile SHM coordination bytes, but it may not grow or
    // replace the frozen authenticated extent; the checks immediately below
    // enforce the exact pre-attach identity and size before watchers arm.
    int mapResult = keeper->pMethods->xShmMap(
        keeper,
        (int)(regionCount - 1),
        LJSQLiteSHMRegionBytes,
        1,
        &mapping
    );
    if (mapResult != SQLITE_OK || mapping == NULL) {
        return LJSQLiteIdentityGuardResultUnsafeSHM;
    }
    guard->shmKeeperMapped = 1;
    for (int index = 0; index < guard->anchorCount; index += 1) {
        LJSQLiteIdentityGuardResult validation =
            ljValidateAnchor(&guard->anchors[index]);
        if (validation != LJSQLiteIdentityGuardResultOK) {
            return validation;
        }
        if (index >= 5) {
            struct stat after;
            if (fstat(guard->anchors[index].descriptor, &after) != 0
                || !ljIdentityEqual(
                    guard->anchors[index].identity,
                    ljIdentity(after)
                )
                || after.st_size
                    != fileStateBefore[index - 5].st_size) {
                return guard->anchors[index].failure;
            }
        }
    }
    return LJSQLiteIdentityGuardResultOK;
}

static LJSQLiteIdentityGuardResult ljValidatePrewarmedParentSHM(
    LJSQLiteIdentityGuard *guard
) {
    if (guard == NULL
        || guard->shmKeeperFile == NULL
        || !guard->shmKeeperMapped
        || guard->shmReferenceMapping == NULL
        || guard->shmReferenceLength == 0) {
        return LJSQLiteIdentityGuardResultUnsafeSHM;
    }
    size_t regionCount =
        guard->shmReferenceLength / LJSQLiteSHMRegionBytes;
    for (size_t index = 0; index < regionCount; index += 1) {
        void volatile *mapping = NULL;
        int mapResult = guard->shmKeeperFile->pMethods->xShmMap(
            guard->shmKeeperFile,
            (int)index,
            LJSQLiteSHMRegionBytes,
            0,
            &mapping
        );
        if (mapResult != SQLITE_OK
            || mapping == NULL
            || !ljSHMMappingMatchesAnchor(
                guard,
                (const void *)mapping,
                (int)index,
                LJSQLiteSHMRegionBytes
            )) {
            return LJSQLiteIdentityGuardResultUnsafeSHM;
        }
    }
    for (int index = 0; index < guard->anchorCount; index += 1) {
        LJSQLiteIdentityGuardResult validation =
            ljValidateAnchor(&guard->anchors[index]);
        if (validation != LJSQLiteIdentityGuardResultOK) {
            return validation;
        }
    }
    return LJSQLiteIdentityGuardResultOK;
}

static int ljGuardedShmMap(
    sqlite3_file *file,
    int page,
    int pageSize,
    int extend,
    void volatile **mapped
) {
    LJGuardedFile *guarded = (LJGuardedFile *)file;
    if (mapped == NULL) {
        (void)ljPoison(
            guarded->guard,
            LJSQLiteIdentityGuardResultUnsafeSHM
        );
        return SQLITE_IOERR_SHMMAP;
    }
    *mapped = NULL;
    if (guarded->controlledKind != LJControlledMain
        || pageSize != LJSQLiteSHMRegionBytes
        || !ljSHMRequestedRangeIsPrewarmed(
            guarded->guard,
            page,
            pageSize
        )) {
        (void)ljPoison(
            guarded->guard,
            LJSQLiteIdentityGuardResultUnsafeSHM
        );
        return SQLITE_IOERR_SHMMAP;
    }
    LJSQLiteIdentityGuardResult preflight =
        ljValidateInternal(guarded->guard, 0);
    if (preflight != LJSQLiteIdentityGuardResultOK) {
        return SQLITE_IOERR_SHMMAP;
    }
    void volatile *parentMapping = NULL;
    int result = guarded->real->pMethods->xShmMap(
        guarded->real,
        page,
        pageSize,
        extend,
        &parentMapping
    );
    LJSQLiteIdentityGuardResult postflight =
        ljValidateInternal(guarded->guard, 0);
    if (result != SQLITE_OK) {
        return result;
    }
    int exactMapping = postflight == LJSQLiteIdentityGuardResultOK
        && parentMapping != NULL
        && ljSHMMappingMatchesAnchor(
            guarded->guard,
            (const void *)parentMapping,
            page,
            pageSize
        );
    LJSQLiteIdentityGuardResult finalPostflight = exactMapping
        ? ljValidateInternal(guarded->guard, 0)
        : postflight;
    if (!exactMapping
        || finalPostflight != LJSQLiteIdentityGuardResultOK) {
        (void)ljPoison(
            guarded->guard,
            LJSQLiteIdentityGuardResultUnsafeSHM
        );
        // The parent owns this mapping and may already have handed out other
        // pages from the same SHM node. Immediate xShmUnmap can invalidate
        // those pointers, so cleanup releases it through the normal path.
        return SQLITE_IOERR_SHMMAP;
    }
    *mapped = parentMapping;
    atomic_fetch_add(&guarded->guard->mainShmMapCount, 1);
    return SQLITE_OK;
}

static int ljGuardedShmLock(
    sqlite3_file *file,
    int offset,
    int count,
    int flags
) {
    LJGuardedFile *guarded = (LJGuardedFile *)file;
    if ((flags & SQLITE_SHM_UNLOCK) != 0) {
        if (guarded->controlledKind != LJControlledMain) {
            (void)ljPoison(
                guarded->guard,
                LJSQLiteIdentityGuardResultUnsafeSHM
            );
            return SQLITE_IOERR_SHMLOCK;
        }
        LJSQLiteIdentityGuardResult preflight =
            ljValidateInternal(guarded->guard, 0);
        int result = guarded->real->pMethods->xShmLock(
            guarded->real, offset, count, flags
        );
        (void)preflight;
        (void)ljValidateInternal(guarded->guard, 0);
        return result;
    }
    if (guarded->controlledKind != LJControlledMain
        || ljValidateInternal(guarded->guard, 0)
            != LJSQLiteIdentityGuardResultOK) {
        return SQLITE_IOERR_SHMLOCK;
    }
    int result = guarded->real->pMethods->xShmLock(
        guarded->real, offset, count, flags
    );
    LJSQLiteIdentityGuardResult postflight =
        ljValidateInternal(guarded->guard, 0);
    if (result == SQLITE_OK
        && postflight != LJSQLiteIdentityGuardResultOK) {
        return SQLITE_IOERR_SHMLOCK;
    }
    return result;
}

static void ljGuardedShmBarrier(sqlite3_file *file) {
    LJGuardedFile *guarded = (LJGuardedFile *)file;
    if (guarded->controlledKind != LJControlledMain
        || ljValidateInternal(guarded->guard, 0)
            != LJSQLiteIdentityGuardResultOK) {
        ljPoison(
            guarded->guard,
            LJSQLiteIdentityGuardResultNamespaceChanged
        );
        return;
    }
    guarded->real->pMethods->xShmBarrier(guarded->real);
    (void)ljValidateInternal(guarded->guard, 0);
}

static int ljGuardedShmUnmap(sqlite3_file *file, int deleteFlag) {
    LJGuardedFile *guarded = (LJGuardedFile *)file;
    if (deleteFlag) {
        atomic_fetch_add(&guarded->guard->unexpectedDeleteCount, 1);
        ljPoison(
            guarded->guard,
            LJSQLiteIdentityGuardResultUnexpectedDelete
        );
        int releaseResult =
            guarded->real->pMethods->xShmUnmap(guarded->real, 0);
        return releaseResult == SQLITE_OK
            ? SQLITE_IOERR_SHMOPEN
            : releaseResult;
    }
    LJSQLiteIdentityGuardResult preflight =
        guarded->controlledKind == LJControlledMain
            ? ljValidateInternal(guarded->guard, 0)
            : LJSQLiteIdentityGuardResultNamespaceChanged;
    // As with xUnlock, unmapping without deletion is cleanup-only. Release
    // the parent mapping even after poison. The guard's monotonic final-safety
    // result still reports the poisoned authority outcome.
    int result = guarded->real->pMethods->xShmUnmap(
        guarded->real, 0
    );
    (void)preflight;
    (void)ljValidateInternal(guarded->guard, 0);
    return result;
}

static int ljGuardedFetch(
    sqlite3_file *file,
    sqlite3_int64 offset,
    int amount,
    void **mapped
) {
    LJGuardedFile *guarded = (LJGuardedFile *)file;
    if (mapped == NULL) {
        return SQLITE_IOERR_MMAP;
    }
    *mapped = NULL;
    if (guarded->controlledKind != LJControlledNone
        && ljValidateInternal(guarded->guard, 0)
            != LJSQLiteIdentityGuardResultOK) {
        return SQLITE_IOERR_MMAP;
    }
    if (guarded->real->pMethods->iVersion < 3
        || guarded->real->pMethods->xFetch == NULL
        || guarded->real->pMethods->xUnfetch == NULL) {
        return SQLITE_OK;
    }
    int result = guarded->real->pMethods->xFetch(
        guarded->real, offset, amount, mapped
    );
    LJSQLiteIdentityGuardResult postflight =
        guarded->controlledKind == LJControlledNone
            ? LJSQLiteIdentityGuardResultOK
            : ljValidateInternal(guarded->guard, 0);
    if (result != SQLITE_OK) {
        if (*mapped != NULL) {
            (void)guarded->real->pMethods->xUnfetch(
                guarded->real, offset, *mapped
            );
        }
        *mapped = NULL;
        return result;
    }
    if (postflight != LJSQLiteIdentityGuardResultOK) {
        if (*mapped != NULL
            && guarded->real->pMethods->xUnfetch != NULL) {
            (void)guarded->real->pMethods->xUnfetch(
                guarded->real, offset, *mapped
            );
        }
        *mapped = NULL;
        return SQLITE_IOERR_MMAP;
    }
    return SQLITE_OK;
}

static int ljGuardedUnfetch(
    sqlite3_file *file,
    sqlite3_int64 offset,
    void *mapped
) {
    LJGuardedFile *guarded = (LJGuardedFile *)file;
    LJSQLiteIdentityGuardResult preflight =
        guarded->controlledKind == LJControlledNone
            ? LJSQLiteIdentityGuardResultOK
            : ljValidateInternal(guarded->guard, 0);
    int result;
    if (guarded->real->pMethods->iVersion < 3
        || guarded->real->pMethods->xUnfetch == NULL) {
        result = SQLITE_OK;
    } else {
        result = guarded->real->pMethods->xUnfetch(
            guarded->real, offset, mapped
        );
    }
    if (guarded->controlledKind != LJControlledNone) {
        (void)preflight;
        (void)ljValidateInternal(guarded->guard, 0);
    }
    return result;
}

static sqlite3_io_methods LJGuardedIOMethods = {
    3,
    ljGuardedClose,
    ljGuardedRead,
    ljGuardedWrite,
    ljGuardedTruncate,
    ljGuardedSync,
    ljGuardedFileSize,
    ljGuardedLock,
    ljGuardedUnlock,
    ljGuardedCheckReservedLock,
    ljGuardedFileControl,
    ljGuardedSectorSize,
    ljGuardedDeviceCharacteristics,
    ljGuardedShmMap,
    ljGuardedShmLock,
    ljGuardedShmBarrier,
    ljGuardedShmUnmap,
    ljGuardedFetch,
    ljGuardedUnfetch
};

static int ljVFSOpen(
    sqlite3_vfs *vfs,
    sqlite3_filename name,
    sqlite3_file *file,
    int flags,
    int *outputFlags
) {
    LJSQLiteIdentityGuard *guard =
        (LJSQLiteIdentityGuard *)vfs->pAppData;
    file->pMethods = NULL;
    LJSQLiteIdentityGuardResult preflight =
        ljValidateInternal(guard, 0);
    if (preflight != LJSQLiteIdentityGuardResultOK) {
        return SQLITE_CANTOPEN;
    }
    LJGuardedFile *guarded = (LJGuardedFile *)file;
    memset(guarded, 0, ljAlignedFileOffset());
    guarded->real = (sqlite3_file *)(
        (unsigned char *)file + ljAlignedFileOffset()
    );
    guarded->guard = guard;
    guarded->controlledKind = ljControlledKind(guard, name, flags);
    int result = guard->parentVFS->xOpen(
        guard->parentVFS,
        name,
        guarded->real,
        flags,
        outputFlags
    );
    if (result != SQLITE_OK) {
        ljCloseRejectedReal(guard, guarded->real);
        return result;
    }
    if (guarded->controlledKind == LJControlledNone
        && ((flags & SQLITE_OPEN_MAIN_DB) != 0
            || (flags & SQLITE_OPEN_WAL) != 0)) {
        ljCloseRejectedReal(guard, guarded->real);
        ljPoison(guard, LJSQLiteIdentityGuardResultUnsafeMain);
        return SQLITE_CANTOPEN;
    }
    if (guarded->real->pMethods == NULL
        || guarded->real->pMethods->iVersion < 2
        || guarded->real->pMethods->xClose == NULL
        || guarded->real->pMethods->xRead == NULL
        || guarded->real->pMethods->xWrite == NULL
        || guarded->real->pMethods->xTruncate == NULL
        || guarded->real->pMethods->xSync == NULL
        || guarded->real->pMethods->xFileSize == NULL
        || guarded->real->pMethods->xLock == NULL
        || guarded->real->pMethods->xUnlock == NULL
        || guarded->real->pMethods->xCheckReservedLock == NULL
        || guarded->real->pMethods->xFileControl == NULL
        || guarded->real->pMethods->xSectorSize == NULL
        || guarded->real->pMethods->xDeviceCharacteristics == NULL
        || guarded->real->pMethods->xShmMap == NULL
        || guarded->real->pMethods->xShmLock == NULL
        || guarded->real->pMethods->xShmBarrier == NULL
        || guarded->real->pMethods->xShmUnmap == NULL) {
        ljCloseRejectedReal(guard, guarded->real);
        ljPoison(guard, LJSQLiteIdentityGuardResultParentVFSChanged);
        return SQLITE_CANTOPEN;
    }
    int moved = 1;
    int movedResult = guarded->real->pMethods->xFileControl(
        guarded->real,
        SQLITE_FCNTL_HAS_MOVED,
        &moved
    );
    LJSQLiteIdentityGuardResult postflight =
        ljValidateInternal(guard, 0);
    if (movedResult != SQLITE_OK
        || moved != 0
        || postflight != LJSQLiteIdentityGuardResultOK) {
        ljCloseRejectedReal(guard, guarded->real);
        ljPoison(
            guard,
            LJSQLiteIdentityGuardResultNamespaceChanged
        );
        return SQLITE_CANTOPEN;
    }
    guarded->base.pMethods = &LJGuardedIOMethods;
    if (guarded->controlledKind == LJControlledMain) {
        atomic_fetch_add(&guard->mainOpenCount, 1);
    } else if (guarded->controlledKind == LJControlledWAL) {
        atomic_fetch_add(&guard->walOpenCount, 1);
    }
    atomic_fetch_add(&guard->activeHandleCount, 1);
    return SQLITE_OK;
}

static int ljVFSDelete(sqlite3_vfs *vfs, const char *name, int syncDir) {
    (void)name;
    (void)syncDir;
    LJSQLiteIdentityGuard *guard =
        (LJSQLiteIdentityGuard *)vfs->pAppData;
    atomic_fetch_add(&guard->unexpectedDeleteCount, 1);
    ljPoison(guard, LJSQLiteIdentityGuardResultUnexpectedDelete);
    return SQLITE_IOERR_DELETE;
}

static int ljVFSAccess(
    sqlite3_vfs *vfs,
    const char *name,
    int flags,
    int *resultOut
) {
    LJSQLiteIdentityGuard *guard =
        (LJSQLiteIdentityGuard *)vfs->pAppData;
    return guard->parentVFS->xAccess(
        guard->parentVFS, name, flags, resultOut
    );
}

static int ljVFSFullPathname(
    sqlite3_vfs *vfs,
    const char *name,
    int outputSize,
    char *output
) {
    LJSQLiteIdentityGuard *guard =
        (LJSQLiteIdentityGuard *)vfs->pAppData;
    return guard->parentVFS->xFullPathname(
        guard->parentVFS, name, outputSize, output
    );
}

static void *ljVFSDlopen(sqlite3_vfs *vfs, const char *name) {
    LJSQLiteIdentityGuard *guard =
        (LJSQLiteIdentityGuard *)vfs->pAppData;
    if (guard->parentVFS->xDlOpen == NULL) {
        return NULL;
    }
    return guard->parentVFS->xDlOpen(guard->parentVFS, name);
}

static void ljVFSDlError(
    sqlite3_vfs *vfs,
    int outputSize,
    char *output
) {
    LJSQLiteIdentityGuard *guard =
        (LJSQLiteIdentityGuard *)vfs->pAppData;
    if (guard->parentVFS->xDlError == NULL) {
        if (outputSize > 0) {
            output[0] = '\0';
        }
        return;
    }
    guard->parentVFS->xDlError(
        guard->parentVFS, outputSize, output
    );
}

static void (*ljVFSDlSym(sqlite3_vfs *vfs, void *handle, const char *name))(
    void
) {
    LJSQLiteIdentityGuard *guard =
        (LJSQLiteIdentityGuard *)vfs->pAppData;
    if (guard->parentVFS->xDlSym == NULL) {
        return NULL;
    }
    return guard->parentVFS->xDlSym(
        guard->parentVFS, handle, name
    );
}

static void ljVFSDlClose(sqlite3_vfs *vfs, void *handle) {
    LJSQLiteIdentityGuard *guard =
        (LJSQLiteIdentityGuard *)vfs->pAppData;
    if (guard->parentVFS->xDlClose != NULL) {
        guard->parentVFS->xDlClose(guard->parentVFS, handle);
    }
}

static int ljVFSRandomness(
    sqlite3_vfs *vfs,
    int amount,
    char *output
) {
    LJSQLiteIdentityGuard *guard =
        (LJSQLiteIdentityGuard *)vfs->pAppData;
    return guard->parentVFS->xRandomness(
        guard->parentVFS, amount, output
    );
}

static int ljVFSSleep(sqlite3_vfs *vfs, int microseconds) {
    LJSQLiteIdentityGuard *guard =
        (LJSQLiteIdentityGuard *)vfs->pAppData;
    return guard->parentVFS->xSleep(
        guard->parentVFS, microseconds
    );
}

static int ljVFSCurrentTime(sqlite3_vfs *vfs, double *timeOut) {
    LJSQLiteIdentityGuard *guard =
        (LJSQLiteIdentityGuard *)vfs->pAppData;
    return guard->parentVFS->xCurrentTime(
        guard->parentVFS, timeOut
    );
}

static int ljVFSGetLastError(
    sqlite3_vfs *vfs,
    int first,
    char *second
) {
    LJSQLiteIdentityGuard *guard =
        (LJSQLiteIdentityGuard *)vfs->pAppData;
    return guard->parentVFS->xGetLastError(
        guard->parentVFS, first, second
    );
}

static int ljVFSCurrentTimeInt64(
    sqlite3_vfs *vfs,
    sqlite3_int64 *timeOut
) {
    LJSQLiteIdentityGuard *guard =
        (LJSQLiteIdentityGuard *)vfs->pAppData;
    return guard->parentVFS->xCurrentTimeInt64(
        guard->parentVFS, timeOut
    );
}

static int ljVFSSetSystemCall(
    sqlite3_vfs *vfs,
    const char *name,
    sqlite3_syscall_ptr call
) {
    (void)vfs;
    (void)name;
    (void)call;
    // Installing a syscall on the parent Unix VFS is process-wide mutation;
    // it would invalidate the assumptions behind every authenticated anchor.
    return SQLITE_NOTFOUND;
}

static sqlite3_syscall_ptr ljVFSGetSystemCall(
    sqlite3_vfs *vfs,
    const char *name
) {
    LJSQLiteIdentityGuard *guard =
        (LJSQLiteIdentityGuard *)vfs->pAppData;
    return guard->parentVFS->xGetSystemCall(
        guard->parentVFS, name
    );
}

static const char *ljVFSNextSystemCall(
    sqlite3_vfs *vfs,
    const char *name
) {
    LJSQLiteIdentityGuard *guard =
        (LJSQLiteIdentityGuard *)vfs->pAppData;
    return guard->parentVFS->xNextSystemCall(
        guard->parentVFS, name
    );
}

static char *ljJoinPath(const char *directory, const char *component) {
    size_t directoryLength = strlen(directory);
    size_t componentLength = strlen(component);
    int needsSlash = directoryLength == 0
        || directory[directoryLength - 1] != '/';
    char *result = malloc(
        directoryLength + (size_t)needsSlash + componentLength + 1
    );
    if (result == NULL) {
        return NULL;
    }
    memcpy(result, directory, directoryLength);
    size_t offset = directoryLength;
    if (needsSlash) {
        result[offset++] = '/';
    }
    memcpy(result + offset, component, componentLength);
    result[offset + componentLength] = '\0';
    return result;
}

static void ljCleanup(LJSQLiteIdentityGuard *guard) {
    if (guard == NULL) {
        return;
    }
    if (ljCloseParentSHMKeeper(guard) != SQLITE_OK) {
        // A failed parent close has ambiguous ownership. Leak the unregistered
        // construction state rather than freeing storage that the parent VFS
        // may still reference.
        return;
    }
    if (guard->shmReferenceMapping != NULL) {
        if (munmap(
                guard->shmReferenceMapping,
                guard->shmReferenceLength
            ) != 0) {
            return;
        }
        guard->shmReferenceMapping = NULL;
        guard->shmReferenceLength = 0;
    }
    if (guard->eventQueue >= 0) {
        close(guard->eventQueue);
    }
    for (int index = guard->anchorCount - 1; index >= 0; index -= 1) {
        close(guard->anchors[index].descriptor);
        free(guard->anchors[index].component);
        free(guard->anchors[index].rootPath);
    }
    free(guard->parentVFSName);
    free(guard->vfsName);
    free(guard->mainPath);
    free(guard->walPath);
    free(guard->shmPath);
    free(guard);
}

LJSQLiteIdentityGuardResult LJSQLiteIdentityGuardCreate(
    const char *issuerParentPath,
    const char *issuerComponent,
    const char *runsComponent,
    const char *runComponent,
    const char *managedComponent,
    const char *databaseComponent,
    LJSQLiteIdentityGuard **guardOut
) {
    if (issuerParentPath == NULL
        || issuerComponent == NULL
        || runsComponent == NULL
        || runComponent == NULL
        || managedComponent == NULL
        || databaseComponent == NULL
        || guardOut == NULL
        || strchr(issuerComponent, '/') != NULL
        || strchr(runsComponent, '/') != NULL
        || strchr(runComponent, '/') != NULL
        || strchr(managedComponent, '/') != NULL
        || strchr(databaseComponent, '/') != NULL) {
        return LJSQLiteIdentityGuardResultInvalidArgument;
    }
    *guardOut = NULL;
    LJSQLiteIdentityGuard *guard = calloc(1, sizeof(*guard));
    if (guard == NULL) {
        return LJSQLiteIdentityGuardResultInvalidArgument;
    }
    atomic_init(&guard->lastResult, LJSQLiteIdentityGuardResultOK);
    atomic_init(&guard->mainOpenCount, 0);
    atomic_init(&guard->walOpenCount, 0);
    atomic_init(&guard->mainShmMapCount, 0);
    atomic_init(&guard->unexpectedDeleteCount, 0);
    atomic_init(&guard->activeHandleCount, 0);
    atomic_init(
        &guard->postSyncMutationTarget,
        LJSQLiteIdentityGuardPostSyncMutationNone
    );
    atomic_init(
        &guard->postCloseMutationTarget,
        LJSQLiteIdentityGuardPostSyncMutationNone
    );
    guard->eventQueue = -1;
    for (int index = 0; index < 8; index += 1) {
        guard->anchors[index].descriptor = -1;
    }
    guard->parentVFS = sqlite3_vfs_find("unix");
    if (guard->parentVFS == NULL
        || guard->parentVFS->zName == NULL
        || guard->parentVFS->iVersion < 1
        || guard->parentVFS->xOpen == NULL
        || guard->parentVFS->xDelete == NULL
        || guard->parentVFS->xAccess == NULL
        || guard->parentVFS->xFullPathname == NULL
        || guard->parentVFS->xRandomness == NULL
        || guard->parentVFS->xSleep == NULL
        || guard->parentVFS->xCurrentTime == NULL
        || guard->parentVFS->xGetLastError == NULL) {
        ljCleanup(guard);
        return LJSQLiteIdentityGuardResultParentVFSChanged;
    }
    guard->parentVFSName = strdup(guard->parentVFS->zName);
    if (guard->parentVFSName == NULL) {
        ljCleanup(guard);
        return LJSQLiteIdentityGuardResultInvalidArgument;
    }

    LJSQLiteIdentityGuardResult result = ljOpenRootAnchor(
        &guard->anchors[guard->anchorCount],
        issuerParentPath
    );
    if (result != LJSQLiteIdentityGuardResultOK) {
        ljCleanup(guard);
        return result;
    }
    guard->anchorCount += 1;
    const char *directoryComponents[] = {
        issuerComponent,
        runsComponent,
        runComponent,
        managedComponent
    };
    for (int index = 0; index < 4; index += 1) {
        result = ljOpenChildAnchor(
            &guard->anchors[guard->anchorCount],
            guard->anchors[guard->anchorCount - 1].descriptor,
            directoryComponents[index],
            1,
            LJSQLiteIdentityGuardResultUnsafeDirectory
        );
        if (result != LJSQLiteIdentityGuardResultOK) {
            ljCleanup(guard);
            return result;
        }
        guard->anchorCount += 1;
    }
    char *walComponent = NULL;
    char *shmComponent = NULL;
    size_t databaseLength = strlen(databaseComponent);
    walComponent = malloc(databaseLength + 5);
    shmComponent = malloc(databaseLength + 5);
    if (walComponent == NULL || shmComponent == NULL) {
        free(walComponent);
        free(shmComponent);
        ljCleanup(guard);
        return LJSQLiteIdentityGuardResultInvalidArgument;
    }
    snprintf(walComponent, databaseLength + 5, "%s-wal", databaseComponent);
    snprintf(shmComponent, databaseLength + 5, "%s-shm", databaseComponent);
    const char *fileComponents[] = {
        databaseComponent,
        walComponent,
        shmComponent
    };
    LJSQLiteIdentityGuardResult fileFailures[] = {
        LJSQLiteIdentityGuardResultUnsafeMain,
        LJSQLiteIdentityGuardResultUnsafeWAL,
        LJSQLiteIdentityGuardResultUnsafeSHM
    };
    int managedDescriptor = guard->anchors[4].descriptor;
    for (int index = 0; index < 3; index += 1) {
        result = ljOpenChildAnchor(
            &guard->anchors[guard->anchorCount],
            managedDescriptor,
            fileComponents[index],
            0,
            fileFailures[index]
        );
        if (result != LJSQLiteIdentityGuardResultOK) {
            free(walComponent);
            free(shmComponent);
            ljCleanup(guard);
            return result;
        }
        guard->anchorCount += 1;
    }
    char *issuerPath = ljJoinPath(issuerParentPath, issuerComponent);
    char *runsPath = issuerPath == NULL
        ? NULL : ljJoinPath(issuerPath, runsComponent);
    char *runPath = runsPath == NULL
        ? NULL : ljJoinPath(runsPath, runComponent);
    char *managedPath = runPath == NULL
        ? NULL : ljJoinPath(runPath, managedComponent);
    guard->mainPath = managedPath == NULL
        ? NULL : ljJoinPath(managedPath, databaseComponent);
    guard->walPath = managedPath == NULL
        ? NULL : ljJoinPath(managedPath, walComponent);
    guard->shmPath = managedPath == NULL
        ? NULL : ljJoinPath(managedPath, shmComponent);
    free(issuerPath);
    free(runsPath);
    free(runPath);
    free(walComponent);
    free(shmComponent);
    free(managedPath);
    if (guard->mainPath == NULL
        || guard->walPath == NULL
        || guard->shmPath == NULL) {
        ljCleanup(guard);
        return LJSQLiteIdentityGuardResultInvalidArgument;
    }
    result = ljCaptureAuthenticatedSHMExtent(guard);
    if (result == LJSQLiteIdentityGuardResultOK) {
        result = ljWarmAuthenticatedParentSHM(guard);
    }
    if (result == LJSQLiteIdentityGuardResultOK) {
        result = ljMapAuthenticatedSHMReference(guard);
    }
    if (result == LJSQLiteIdentityGuardResultOK) {
        result = ljValidatePrewarmedParentSHM(guard);
    }
    if (result != LJSQLiteIdentityGuardResultOK) {
        ljCleanup(guard);
        return result;
    }

    guard->eventQueue = kqueue();
    if (guard->eventQueue < 0) {
        ljCleanup(guard);
        return LJSQLiteIdentityGuardResultNamespaceChanged;
    }
    struct kevent changes[8];
    for (int index = 0; index < guard->anchorCount; index += 1) {
        unsigned int notes =
            NOTE_DELETE | NOTE_RENAME | NOTE_REVOKE | NOTE_ATTRIB | NOTE_LINK;
        if (index < 5) {
            notes |= NOTE_WRITE;
        }
        EV_SET(
            &changes[index],
            (uintptr_t)guard->anchors[index].descriptor,
            EVFILT_VNODE,
            EV_ADD | EV_CLEAR,
            notes,
            0,
            NULL
        );
    }
    if (kevent(
            guard->eventQueue,
            changes,
            guard->anchorCount,
            NULL,
            0,
            NULL
        ) != 0) {
        ljCleanup(guard);
        return LJSQLiteIdentityGuardResultNamespaceChanged;
    }

    static atomic_uint_fast64_t nextIdentifier = 1;
    uint64_t identifier = atomic_fetch_add(&nextIdentifier, 1);
    char nameBuffer[96];
    snprintf(
        nameBuffer,
        sizeof(nameBuffer),
        "localjournal-fixture-identity-%d-%llu",
        getpid(),
        (unsigned long long)identifier
    );
    guard->vfsName = strdup(nameBuffer);
    if (guard->vfsName == NULL) {
        ljCleanup(guard);
        return LJSQLiteIdentityGuardResultInvalidArgument;
    }
    int supportsVersionThree =
        guard->parentVFS->iVersion >= 3
        && guard->parentVFS->xCurrentTimeInt64 != NULL
        && guard->parentVFS->xSetSystemCall != NULL
        && guard->parentVFS->xGetSystemCall != NULL
        && guard->parentVFS->xNextSystemCall != NULL;
    int supportsVersionTwo =
        guard->parentVFS->iVersion >= 2
        && guard->parentVFS->xCurrentTimeInt64 != NULL;
    guard->vfs.iVersion = supportsVersionThree
        ? 3
        : (supportsVersionTwo ? 2 : 1);
    guard->vfs.szOsFile =
        (int)(ljAlignedFileOffset() + (size_t)guard->parentVFS->szOsFile);
    guard->vfs.mxPathname = guard->parentVFS->mxPathname;
    guard->vfs.zName = guard->vfsName;
    guard->vfs.pAppData = guard;
    guard->vfs.xOpen = ljVFSOpen;
    guard->vfs.xDelete = ljVFSDelete;
    guard->vfs.xAccess = ljVFSAccess;
    guard->vfs.xFullPathname = ljVFSFullPathname;
    guard->vfs.xDlOpen = ljVFSDlopen;
    guard->vfs.xDlError = ljVFSDlError;
    guard->vfs.xDlSym = ljVFSDlSym;
    guard->vfs.xDlClose = ljVFSDlClose;
    guard->vfs.xRandomness = ljVFSRandomness;
    guard->vfs.xSleep = ljVFSSleep;
    guard->vfs.xCurrentTime = ljVFSCurrentTime;
    guard->vfs.xGetLastError = ljVFSGetLastError;
    guard->vfs.xCurrentTimeInt64 =
        supportsVersionTwo ? ljVFSCurrentTimeInt64 : NULL;
    guard->vfs.xSetSystemCall =
        supportsVersionThree ? ljVFSSetSystemCall : NULL;
    guard->vfs.xGetSystemCall =
        supportsVersionThree ? ljVFSGetSystemCall : NULL;
    guard->vfs.xNextSystemCall =
        supportsVersionThree ? ljVFSNextSystemCall : NULL;
    if (sqlite3_vfs_register(&guard->vfs, 0) != SQLITE_OK) {
        ljCleanup(guard);
        return LJSQLiteIdentityGuardResultRegistrationFailed;
    }
    result = ljValidateInternal(guard, 0);
    if (result != LJSQLiteIdentityGuardResultOK) {
        if (sqlite3_vfs_unregister(&guard->vfs) == SQLITE_OK) {
            ljCleanup(guard);
        }
        return result;
    }
    *guardOut = guard;
    return LJSQLiteIdentityGuardResultOK;
}

const char *LJSQLiteIdentityGuardVFSName(
    const LJSQLiteIdentityGuard *guard
) {
    return guard == NULL ? NULL : guard->vfsName;
}

LJSQLiteIdentityGuardResult LJSQLiteIdentityGuardValidate(
    LJSQLiteIdentityGuard *guard,
    int requireSQLiteObservations
) {
    return ljValidateInternal(guard, requireSQLiteObservations);
}

LJSQLiteIdentityGuardObservation LJSQLiteIdentityGuardGetObservation(
    const LJSQLiteIdentityGuard *guard
) {
    LJSQLiteIdentityGuardObservation result = {0, 0, 0, 0};
    if (guard != NULL) {
        result.mainOpenCount = atomic_load(&guard->mainOpenCount);
        result.walOpenCount = atomic_load(&guard->walOpenCount);
        result.mainShmMapCount = atomic_load(&guard->mainShmMapCount);
        result.unexpectedDeleteCount =
            atomic_load(&guard->unexpectedDeleteCount);
    }
    return result;
}

void LJSQLiteIdentityGuardSetPostSyncMutationForTesting(
    LJSQLiteIdentityGuard *guard,
    LJSQLiteIdentityGuardPostSyncMutationTarget target
) {
    if (guard != NULL) {
        atomic_store(&guard->postSyncMutationTarget, (int)target);
    }
}

void LJSQLiteIdentityGuardSetPostCloseMutationForTesting(
    LJSQLiteIdentityGuard *guard,
    LJSQLiteIdentityGuardPostSyncMutationTarget target
) {
    if (guard != NULL) {
        atomic_store(&guard->postCloseMutationTarget, (int)target);
    }
}

LJSQLiteIdentityGuardResult LJSQLiteIdentityGuardDestroy(
    LJSQLiteIdentityGuard *guard,
    LJSQLiteIdentityGuardResult *finalSafetyResultOut
) {
    if (guard == NULL) {
        return LJSQLiteIdentityGuardResultInvalidArgument;
    }
    if (atomic_load(&guard->activeHandleCount) != 0) {
        ljPoison(guard, LJSQLiteIdentityGuardResultRegistrationFailed);
        return LJSQLiteIdentityGuardResultRegistrationFailed;
    }
    LJSQLiteIdentityGuardResult result = ljValidateInternal(guard, 0);
    if (ljCloseParentSHMKeeper(guard) != SQLITE_OK) {
        (void)ljPoison(
            guard,
            LJSQLiteIdentityGuardResultRegistrationFailed
        );
        return LJSQLiteIdentityGuardResultRegistrationFailed;
    }
    if (guard->shmReferenceMapping != NULL) {
        if (munmap(
                guard->shmReferenceMapping,
                guard->shmReferenceLength
            ) != 0) {
            (void)ljPoison(
                guard,
                LJSQLiteIdentityGuardResultRegistrationFailed
            );
            return LJSQLiteIdentityGuardResultRegistrationFailed;
        }
        guard->shmReferenceMapping = NULL;
        guard->shmReferenceLength = 0;
    }
    int unregisterResult = sqlite3_vfs_unregister(&guard->vfs);
    if (unregisterResult != SQLITE_OK) {
        ljPoison(guard, LJSQLiteIdentityGuardResultRegistrationFailed);
        return LJSQLiteIdentityGuardResultRegistrationFailed;
    }
    if (finalSafetyResultOut != NULL) {
        *finalSafetyResultOut = result;
    }
    ljCleanup(guard);
    return LJSQLiteIdentityGuardResultOK;
}
