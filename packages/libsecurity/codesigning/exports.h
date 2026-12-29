#pragma once

#define __API_AVAILABLE_PLATFORM_bridgeos(x) bridgeos, introduced = x
#define __API_UNAVAILABLE_PLATFORM_bridgeos bridgeos, unavailable

#pragma GCC visibility push(default)
#include <Security/CMSDecoder.h>
#include <Security/CMSEncoder.h>
#include <Security/CMSPrivate.h>
#include <Security/SecCodeHost.h>
#include <Security/SecCodePriv.h>
#include <Security/SecCodeSigner.h>
#include <Security/SecCodeSignerRemote.h>
#include <Security/SecRequirementPriv.h>
#include <Security/SecRequirementPrivLWCR.h>
#include <Security/SecStaticCodePriv.h>
#pragma GCC visibility pop
