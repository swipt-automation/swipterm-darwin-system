#pragma once

#import <Foundation/Foundation.h>

// AVFAudio, which only the programs that play or speak something need.
void *audio_library(void);
Class audio_class(NSString *name);
