#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef uint32_t (*LGEInternAtomFn)(const char *);
typedef void (*LGEAddFilterFn)(uint32_t, const void *);
typedef void (*LGEStopEncodersFn)(void *);

typedef struct LGEResolvedSymbols {
    LGEInternAtomFn internAtom;
    LGEAddFilterFn addFilter;
    LGEStopEncodersFn stopEncoders;
    const void *gaussianDescriptor;
    const uintptr_t *gaussianVtable;
    const uintptr_t *filterTableSlot;
    int renderSlot;
    int edgeInfoSlot;       // May be -1 if already hooked by another coexisting tweak
    ptrdiff_t commandBufferOffset;
} LGEResolvedSymbols;

uintptr_t LGEStripCode(uintptr_t ptr);
uintptr_t LGEStripData(uintptr_t ptr);
void *LGEMakeCallable(uintptr_t ptr);

bool LGEResolverInit(void);
bool LGEResolveSymbols(LGEResolvedSymbols *out, unsigned osMajor);
const char *LGEResolverLastError(void);

#ifdef __cplusplus
}
#endif
