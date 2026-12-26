#pragma once

#include <os/log.h>

#define secinfo(scope, ...) os_log_debug(OS_LOG_DEFAULT, __VA_ARGS__)
#define secdebug secinfo
#define secinfoenabled(scope) os_log_debug_enabled(OS_LOG_DEFAULT)
#define secnotice(scope, ...) os_log_info(OS_LOG_DEFAULT, __VA_ARGS__)
#define secwarning(...) os_log(OS_LOG_DEFAULT, __VA_ARGS__)
#define secerror(...) os_log_error(OS_LOG_DEFAULT, __VA_ARGS__)
