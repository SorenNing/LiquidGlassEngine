#pragma once
#import <CoreGraphics/CoreGraphics.h>
#include <stdbool.h>
#include <stdint.h>
#include "../common/LGEProtocol.h"

#ifdef __cplusplus
extern "C" {
#endif

// Query live backend status from Darwin notify state slot (zero disk I/O)
bool LGEQueryBackendStatus(LGEBackendStatusCode *outCode, LGEPerformanceTier *outTier, uint32_t *outPid);

// Parameter slot pool (16 independent slots)
int32_t LGEAcquireParamSlot(void);
void LGEReleaseParamSlot(int32_t slotIndex);
bool LGEWriteParamSlot(int32_t slotIndex, const LGESlotParams *params);

// Compact R8Unorm SDF texture pool (8 independent slots, max 256KB each)
int32_t LGEAcquireSdfSlot(void);
void LGEReleaseSdfSlot(int32_t slotIndex);
bool LGEPublishCompactPathSdf(int32_t slotIndex,
                              CGPathRef path,
                              CGSize viewSizePoints,
                              float renderScale,
                              float bezelPoints,
                              uint64_t *inOutLastHash);

#ifdef __cplusplus
}
#endif
