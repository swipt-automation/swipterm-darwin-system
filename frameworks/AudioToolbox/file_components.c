// The host has no components of type 'afil' and takes none from a guest, so no instance passed here can be one.
#include <MacTypes.h>
#include "swipterm.h"

enum { badComponentInstance = (OSStatus)0x80008001 };

#define AUDIO_FILE_COMPONENT(function)                                                                                 \
    SWIPTERM_EXPORT OSStatus AudioFileComponent##function(void) {                                                      \
        return badComponentInstance;                                                                                   \
    }

AUDIO_FILE_COMPONENT(CloseFile)
AUDIO_FILE_COMPONENT(CountUserData)
AUDIO_FILE_COMPONENT(Create)
AUDIO_FILE_COMPONENT(CreateURL)
AUDIO_FILE_COMPONENT(DataIsThisFormat)
AUDIO_FILE_COMPONENT(ExtensionIsThisFormat)
AUDIO_FILE_COMPONENT(FileDataIsThisFormat)
AUDIO_FILE_COMPONENT(FileIsThisFormat)
AUDIO_FILE_COMPONENT(GetGlobalInfo)
AUDIO_FILE_COMPONENT(GetGlobalInfoSize)
AUDIO_FILE_COMPONENT(GetProperty)
AUDIO_FILE_COMPONENT(GetPropertyInfo)
AUDIO_FILE_COMPONENT(GetUserData)
AUDIO_FILE_COMPONENT(GetUserDataAtOffset)
AUDIO_FILE_COMPONENT(GetUserDataSize)
AUDIO_FILE_COMPONENT(GetUserDataSize64)
AUDIO_FILE_COMPONENT(Initialize)
AUDIO_FILE_COMPONENT(InitializeWithCallbacks)
AUDIO_FILE_COMPONENT(OpenFile)
AUDIO_FILE_COMPONENT(OpenURL)
AUDIO_FILE_COMPONENT(OpenWithCallbacks)
AUDIO_FILE_COMPONENT(Optimize)
AUDIO_FILE_COMPONENT(ReadBytes)
AUDIO_FILE_COMPONENT(ReadPacketData)
AUDIO_FILE_COMPONENT(ReadPackets)
AUDIO_FILE_COMPONENT(RemoveUserData)
AUDIO_FILE_COMPONENT(SetProperty)
AUDIO_FILE_COMPONENT(SetUserData)
AUDIO_FILE_COMPONENT(WriteBytes)
AUDIO_FILE_COMPONENT(WritePackets)
