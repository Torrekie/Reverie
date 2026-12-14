#import "../Shared/SGCapability.h"

typedef struct {
    SGCapability fixedData;
    SGCapability hideDetails;
} SGWiFiCapabilities;

SGWiFiCapabilities SGReadWiFiCapabilities(void);
SGCapability SGReadCellularCapability(void);
SGCapability SGReadNetworkPathCapability(void);
SGCapability SGReadVPNCapability(void);
