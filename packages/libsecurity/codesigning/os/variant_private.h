#pragma once

#include <stdbool.h>
#include <sys/cdefs.h>

__BEGIN_DECLS

bool os_variant_allows_internal_security_policies(const char *subsystem);

__END_DECLS
