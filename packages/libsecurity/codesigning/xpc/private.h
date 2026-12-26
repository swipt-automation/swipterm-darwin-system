#pragma once

#include <bsm/audit.h>
#include <xpc/xpc.h>

__BEGIN_DECLS

void xpc_connection_get_audit_token(xpc_connection_t connection, audit_token_t *token);

__END_DECLS
