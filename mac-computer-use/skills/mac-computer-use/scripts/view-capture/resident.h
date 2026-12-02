#include <stdint.h>
typedef struct __attribute__((packed)) {
    char magic[8];
    uint64_t abi, pid, startSec, startUsec, sequence, expiresUnixMS, payloadLength;
    char owner[37], operationID[37], device[37], executable[1024], image[1024], imageUUID[37], digest[65];
} ResidentRequest;
static_assert(sizeof(ResidentRequest) == 2325, "resident ABI layout changed");
extern "C" __attribute__((visibility("default"))) int mac_cu_resident_submit_v2(const char *directory);
