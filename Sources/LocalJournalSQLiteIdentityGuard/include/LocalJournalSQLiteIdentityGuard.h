#ifndef LOCAL_JOURNAL_SQLITE_IDENTITY_GUARD_H
#define LOCAL_JOURNAL_SQLITE_IDENTITY_GUARD_H

#include <sqlite3.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct LJSQLiteIdentityGuard LJSQLiteIdentityGuard;

typedef enum LJSQLiteIdentityGuardResult {
    LJSQLiteIdentityGuardResultOK = 0,
    LJSQLiteIdentityGuardResultInvalidArgument = 1,
    LJSQLiteIdentityGuardResultUnsafeDirectory = 2,
    LJSQLiteIdentityGuardResultUnsafeMain = 3,
    LJSQLiteIdentityGuardResultUnsafeWAL = 4,
    LJSQLiteIdentityGuardResultUnsafeSHM = 5,
    LJSQLiteIdentityGuardResultNamespaceChanged = 6,
    LJSQLiteIdentityGuardResultParentVFSChanged = 7,
    LJSQLiteIdentityGuardResultRegistrationFailed = 8,
    LJSQLiteIdentityGuardResultObservationMissing = 9,
    LJSQLiteIdentityGuardResultUnexpectedDelete = 10
} LJSQLiteIdentityGuardResult;

typedef struct LJSQLiteIdentityGuardObservation {
    int32_t mainOpenCount;
    int32_t walOpenCount;
    int32_t mainShmMapCount;
    int32_t unexpectedDeleteCount;
} LJSQLiteIdentityGuardObservation;

typedef enum LJSQLiteIdentityGuardPostSyncMutationTarget {
    LJSQLiteIdentityGuardPostSyncMutationNone = 0,
    LJSQLiteIdentityGuardPostSyncMutationMain = 1,
    LJSQLiteIdentityGuardPostSyncMutationWAL = 2,
    LJSQLiteIdentityGuardPostSyncMutationSHM = 3,
    LJSQLiteIdentityGuardPostSyncMutationManaged = 4,
    LJSQLiteIdentityGuardPostSyncMutationRun = 5
} LJSQLiteIdentityGuardPostSyncMutationTarget;

LJSQLiteIdentityGuardResult LJSQLiteIdentityGuardCreate(
    const char *issuerParentPath,
    const char *issuerComponent,
    const char *runsComponent,
    const char *runComponent,
    const char *managedComponent,
    const char *databaseComponent,
    LJSQLiteIdentityGuard **guardOut
);

const char *LJSQLiteIdentityGuardVFSName(
    const LJSQLiteIdentityGuard *guard
);

LJSQLiteIdentityGuardResult LJSQLiteIdentityGuardValidate(
    LJSQLiteIdentityGuard *guard,
    int requireSQLiteObservations
);

LJSQLiteIdentityGuardObservation LJSQLiteIdentityGuardGetObservation(
    const LJSQLiteIdentityGuard *guard
);

void LJSQLiteIdentityGuardSetPostSyncMutationForTesting(
    LJSQLiteIdentityGuard *guard,
    LJSQLiteIdentityGuardPostSyncMutationTarget target
);

void LJSQLiteIdentityGuardSetPostCloseMutationForTesting(
    LJSQLiteIdentityGuard *guard,
    LJSQLiteIdentityGuardPostSyncMutationTarget target
);

LJSQLiteIdentityGuardResult LJSQLiteIdentityGuardDestroy(
    LJSQLiteIdentityGuard *guard,
    LJSQLiteIdentityGuardResult *finalSafetyResultOut
);

#ifdef __cplusplus
}
#endif

#endif
