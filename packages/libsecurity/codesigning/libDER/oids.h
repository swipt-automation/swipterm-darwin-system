#pragma once

#include <libDER/DERItem.h>

__BEGIN_DECLS

extern const DERItem oidCommonName;
extern const DERItem oidCountryName;
extern const DERItem oidDescription;
extern const DERItem oidLocalityName;
extern const DERItem oidOrganizationName;
extern const DERItem oidOrganizationalUnitName;
extern const DERItem oidStateOrProvinceName;

__END_DECLS

#define OID(name, ...)                                                                                                 \
    static DERByte name##Bytes[] = {__VA_ARGS__};                                                                      \
    static const DERItem name = {name##Bytes, sizeof(name##Bytes)}
OID(oidCollectiveOrganizationName, 0x55, 4, 10, 1);
OID(oidCollectiveOrganizationalUnitName, 0x55, 4, 11, 1);
OID(oidCollectiveStateOrProvinceName, 0x55, 4, 8, 1);
OID(oidStreetAddress, 0x55, 4, 9);
OID(oidCollectiveStreetAddress, 0x55, 4, 9, 1);
OID(oidUserId, 9, 0x92, 0x26, 0x89, 0x93, 0xf2, 0x2c, 100, 1, 1);
OID(oidAppleExtendedKeyUsageCodeSigningDev, 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x63, 100, 4, 1, 1);
#undef OID
