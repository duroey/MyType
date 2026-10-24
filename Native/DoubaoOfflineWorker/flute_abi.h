/* Static ABI recovery for one authorized DoubaoIme ARM64 client image.
 * Engine, executor, tensor I/O and cleanup calls were validated with the complete offline pipeline.
 * Logging callback declarations remain inferred and are not used by this worker.
 * Resolve addresses as image_header + RVA; the unslid image base is 0x100000000.
 * Input data_type 2 is a one-byte tensor element, not a PCM sample format.
 */
#ifndef RECOVERED_DOUBAO_FLUTE_ABI_H
#define RECOVERED_DOUBAO_FLUTE_ABI_H
#include <stdint.h>
#include <stddef.h>

typedef void *RecoveredFluteHandle;

typedef struct RecoveredFluteLogRecord {
    uint64_t unknown_00;
    int32_t severity;
    uint32_t unknown_0c;
    const char *message;
} RecoveredFluteLogRecord;
/* The original callback reads only argument 1; argument 2 is inferred. */
typedef void (*RecoveredFluteLogCallback)(const RecoveredFluteLogRecord *, void *);
typedef int32_t (*RecoveredRegisterLogCallback)(RecoveredFluteLogCallback, void *);
typedef int32_t (*RecoveredEngineCreate)(RecoveredFluteHandle *);
typedef int32_t (*RecoveredEngineInitialize)(RecoveredFluteHandle);
/* The pointed-to guard callback ABI is unknown; pass getter result intact. */
typedef void *(*RecoveredBuiltinEncodeDataGuardCallbackGetter)(void);
typedef int32_t (*RecoveredRegisterEncodeDataGuardCallbackV2)(void *);
typedef int32_t (*RecoveredFilesystemInit)(RecoveredFluteHandle *, const char *);
typedef int32_t (*RecoveredResourceCreate)(RecoveredFluteHandle *, RecoveredFluteHandle, const char *, const char *);
typedef int32_t (*RecoveredEngineLoadResource)(RecoveredFluteHandle, RecoveredFluteHandle, const char *);
typedef int32_t (*RecoveredExecutorCreate)(RecoveredFluteHandle, RecoveredFluteHandle *, const char *, const char *);
typedef int32_t (*RecoveredExecutorStart)(RecoveredFluteHandle);
typedef int32_t (*RecoveredExecutorSetInput)(RecoveredFluteHandle, const void *, const int64_t *, uint64_t, int32_t, int32_t);
typedef int32_t (*RecoveredExecutorRun)(RecoveredFluteHandle);
typedef int32_t (*RecoveredExecutorSetInputEnd)(RecoveredFluteHandle);
typedef int32_t (*RecoveredGetOutputNum)(RecoveredFluteHandle, int32_t *);
typedef int32_t (*RecoveredGetOutputShapeDim)(RecoveredFluteHandle, int32_t, uint64_t *);
typedef int32_t (*RecoveredGetOutputShape)(RecoveredFluteHandle, int32_t, int64_t *);
/* Argument 4 is element_count; required capacity is count * dtype width. */
typedef int32_t (*RecoveredGetOutput)(RecoveredFluteHandle, int32_t, void *, uint64_t);
typedef int32_t (*RecoveredExecutorFree)(RecoveredFluteHandle);
typedef int32_t (*RecoveredEngineUnloadResource)(RecoveredFluteHandle, const char *);
typedef int32_t (*RecoveredFilesystemFree)(RecoveredFluteHandle);
typedef int32_t (*RecoveredEngineFree)(RecoveredFluteHandle);

#define RECOVERED_RegisterLogCallback_RVA UINT64_C(0x359484)
#define RECOVERED_BuiltinLogCallback_RVA UINT64_C(0x2e33e0)
#define RECOVERED_EngineCreate_RVA UINT64_C(0x359514)
#define RECOVERED_EngineInitialize_RVA UINT64_C(0x359838)
#define RECOVERED_BuiltinEncodeDataGuardCallbackGetter_RVA UINT64_C(0x25fea4)
#define RECOVERED_RegisterEncodeDataGuardCallbackV2_RVA UINT64_C(0x3593f4)
#define RECOVERED_FilesystemInit_RVA UINT64_C(0x3595f0)
#define RECOVERED_ResourceCreate_RVA UINT64_C(0x35971c)
#define RECOVERED_EngineLoadResource_RVA UINT64_C(0x35983c)
#define RECOVERED_ExecutorCreate_RVA UINT64_C(0x359c6c)
#define RECOVERED_ExecutorStart_RVA UINT64_C(0x35b528)
#define RECOVERED_ExecutorSetInput_RVA UINT64_C(0x359d00)
#define RECOVERED_ExecutorRun_RVA UINT64_C(0x35b7d4)
#define RECOVERED_ExecutorSetInputEnd_RVA UINT64_C(0x35a130)
#define RECOVERED_GetOutputNum_RVA UINT64_C(0x35b2a8)
#define RECOVERED_GetOutputShapeDim_RVA UINT64_C(0x35a9dc)
#define RECOVERED_GetOutputShape_RVA UINT64_C(0x35ae44)
#define RECOVERED_GetOutput_RVA UINT64_C(0x35a3dc)
#define RECOVERED_ExecutorFree_RVA UINT64_C(0x35bc64)
#define RECOVERED_EngineUnloadResource_RVA UINT64_C(0x359980)
#define RECOVERED_FilesystemFree_RVA UINT64_C(0x35bc88)
#define RECOVERED_EngineFree_RVA UINT64_C(0x35bce4)

#endif
