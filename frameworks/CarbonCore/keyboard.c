#include <CoreServices/CoreServices.h>
#include <string.h>
#include "swipterm.h"

#pragma clang diagnostic ignored "-Wdeprecated-declarations"

SWIPTERM_EXPORT short CharacterByteType(Ptr text, short offset, ScriptCode script) {
    if (!text || offset < 0) {
        return smSingleByte;
    }
    const unsigned char *bytes = (const unsigned char *)text;
    for (int i = 0; i <= offset; i++) {
        unsigned c = bytes[i];
        bool lead = script == smJapanese ? ((c >= 0x81 && c <= 0x9f) || (c >= 0xe0 && c <= 0xfc))
                                         : (script == smTradChinese || script == smSimpChinese || script == smKorean) &&
                                               c >= 0x81 && c <= 0xfe;
        if (!lead) {
            continue;
        }
        if (i == offset) {
            return smFirstByte;
        }
        if (++i == offset) {
            return smLastByte;
        }
    }
    return smSingleByte;
}

SWIPTERM_EXPORT short TUCharacterByteType(Ptr text, short offset, ScriptCode script) {
    return CharacterByteType(text, offset, script);
}

SWIPTERM_EXPORT OSStatus UCKeyboardLayoutStringMax(const UCKeyboardLayout *layout, UniCharCount *maximum) {
    if (!layout || !maximum || layout->keyLayoutHeaderFormat != kUCKeyLayoutHeaderFormat) {
        return paramErr;
    }
    *maximum = 1;
    if (layout->keyLayoutFeatureInfoOffset) {
        const UCKeyLayoutFeatureInfo *info =
            (const void *)((const uint8_t *)layout + layout->keyLayoutFeatureInfoOffset);
        *maximum = info->maxOutputStringLength;
    }
    return noErr;
}

static OSStatus append_output(const uint8_t *base, const UCKeyboardTypeHeader *keyboard, UInt16 value,
                              UniCharCount capacity, UniCharCount *length, UniChar *output) {
    if (value >= 0xfffe) {
        return noErr;
    }
    const UniChar *chars = &value;
    unsigned count = 1;
    if ((value & kUCKeyOutputTestForIndexMask) == kUCKeyOutputSequenceIndexMask &&
        keyboard->keySequenceDataIndexOffset) {
        const UCKeySequenceDataIndex *sequences = (const void *)(base + keyboard->keySequenceDataIndexOffset);
        unsigned index = value & kUCKeyOutputGetIndexMask;
        if (index < sequences->charSequenceCount) {
            unsigned start = sequences->charSequenceOffsets[index], end = sequences->charSequenceOffsets[index + 1];
            if (start > end || (end - start) % 2) {
                return paramErr;
            }
            chars = (const void *)((const uint8_t *)sequences + start);
            count = (end - start) / 2;
        }
    }
    if (count > capacity - *length) {
        return kUCOutputBufferTooSmall;
    }
    memcpy(output + *length, chars, count * sizeof(*chars));
    *length += count;
    return noErr;
}

SWIPTERM_EXPORT OSStatus UCKeyTranslate(const UCKeyboardLayout *layout, UInt16 key, UInt16 action, UInt32 modifiers,
                                        UInt32 keyboardType, OptionBits options, UInt32 *state, UniCharCount capacity,
                                        UniCharCount *length, UniChar output[]) {
    if (!layout || !state || !length || !output || action > kUCKeyActionDisplay ||
        layout->keyLayoutHeaderFormat != kUCKeyLayoutHeaderFormat || !layout->keyboardTypeCount) {
        return paramErr;
    }
    *length = 0;
    const uint8_t *base = (const uint8_t *)layout;
    const UCKeyboardTypeHeader *keyboard = layout->keyboardTypeList;
    for (UInt32 i = 0; i < layout->keyboardTypeCount; ++i) {
        const UCKeyboardTypeHeader *item = &layout->keyboardTypeList[i];
        if (keyboardType >= item->keyboardTypeFirst && keyboardType <= item->keyboardTypeLast) {
            keyboard = item;
            break;
        }
    }
    const UCKeyModifiersToTableNum *map = (const void *)(base + keyboard->keyModifiersToTableNumOffset);
    const UCKeyToCharTableIndex *tables = (const void *)(base + keyboard->keyToCharTableIndexOffset);
    unsigned number = modifiers < map->modifiersCount ? map->tableNum[modifiers] : map->defaultTableNum;
    if (number >= tables->keyToCharTableCount || key >= tables->keyToCharTableSize) {
        return paramErr;
    }
    const UCKeyOutput *keys = (const void *)(base + tables->keyToCharTableOffsets[number]);
    UInt16 value = keys[key];
    UInt32 previous = *state, next = 0;
    if ((value & kUCKeyOutputTestForIndexMask) == kUCKeyOutputStateIndexMask && keyboard->keyStateRecordsIndexOffset) {
        const UCKeyStateRecordsIndex *records = (const void *)(base + keyboard->keyStateRecordsIndexOffset);
        unsigned index = value & kUCKeyOutputGetIndexMask;
        if (index < records->keyStateRecordCount) {
            const UCKeyStateRecord *record = (const void *)(base + records->keyStateRecordOffsets[index]);
            value = record->stateZeroCharData;
            next = record->stateZeroNextState;
            for (unsigned i = 0; previous && i < record->stateEntryCount; ++i) {
                if (record->stateEntryFormat == kUCKeyStateEntryTerminalFormat) {
                    const UCKeyStateEntryTerminal *entries = (const void *)record->stateEntryData;
                    if (entries[i].curState != previous) {
                        continue;
                    }
                    value = entries[i].charData;
                    next = 0;
                } else {
                    const UCKeyStateEntryRange *ranges = (const void *)record->stateEntryData;
                    unsigned delta = previous - ranges[i].curStateStart;
                    if (delta > ranges[i].curStateRange) {
                        continue;
                    }
                    value = ranges[i].charData + delta * ranges[i].deltaMultiplier;
                    next = ranges[i].nextState;
                }
                previous = 0;
                break;
            }
        }
    }
    if ((options & kUCKeyTranslateNoDeadKeysMask || action == kUCKeyActionDisplay) && next) {
        previous = next;
        next = 0;
    }
    if (previous && keyboard->keyStateTerminatorsOffset) {
        const UCKeyStateTerminators *terms = (const void *)(base + keyboard->keyStateTerminatorsOffset);
        if (previous <= terms->keyStateTerminatorCount) {
            OSStatus error =
                append_output(base, keyboard, terms->keyStateTerminators[previous - 1], capacity, length, output);
            if (error) {
                return error;
            }
        }
    }
    OSStatus error = append_output(base, keyboard, value, capacity, length, output);
    if (!error && action != kUCKeyActionUp) {
        *state = next;
    }
    return error;
}
