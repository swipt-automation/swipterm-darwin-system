// The releases that dyld's private header of Apple's SDK defines and its published one lacks, as macOS releases.
#define DYLD_MACOSX_VERSION_10_9 0x000A0900
#define dyld_fall_2022_os_versions ((dyld_build_version_t){PLATFORM_MACOS, 0x000D0000})
#define dyld_fall_2023_os_versions ((dyld_build_version_t){PLATFORM_MACOS, 0x000E0000})
#define dyld_2024_SU_E_os_versions ((dyld_build_version_t){PLATFORM_MACOS, 0x000F0400})
