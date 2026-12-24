// The object identifiers of the GSS-API are variables here and macros in GSS.framework.
#include "swipterm.h"

#include <GSS/GSS.h>

#define OID(name, descriptor) SWIPTERM_EXPORT const gss_OID swipterm_##name __asm__("_" #name) = &descriptor

static gss_OID_desc krb5_old = {5, "\x2b\x05\x01\x05\x02"};

OID(GSS_C_NT_ANONYMOUS, __gss_c_nt_anonymous_oid_desc);
OID(GSS_C_NT_EXPORT_NAME, __gss_c_nt_export_name_oid_desc);
OID(GSS_C_NT_HOSTBASED_SERVICE, __gss_c_nt_hostbased_service_oid_desc);
OID(GSS_C_NT_HOSTBASED_SERVICE_X, __gss_c_nt_hostbased_service_x_oid_desc);
OID(GSS_C_NT_MACHINE_UID_NAME, __gss_c_nt_machine_uid_name_oid_desc);
OID(GSS_C_NT_STRING_UID_NAME, __gss_c_nt_string_uid_name_oid_desc);
OID(GSS_C_NT_USER_NAME, __gss_c_nt_user_name_oid_desc);
OID(GSS_KRB5_MECHANISM, __gss_krb5_mechanism_oid_desc);
OID(GSS_KRB5_NT_MACHINE_UID_NAME, __gss_c_nt_machine_uid_name_oid_desc);
OID(GSS_KRB5_NT_PRINCIPAL_NAME, __gss_krb5_nt_principal_name_oid_desc);
OID(GSS_KRB5_NT_STRING_UID_NAME, __gss_c_nt_string_uid_name_oid_desc);
OID(GSS_KRB5_NT_USER_NAME, __gss_c_nt_user_name_oid_desc);
OID(gss_mech_krb5, __gss_krb5_mechanism_oid_desc);
OID(gss_mech_krb5_old, krb5_old);
OID(gss_nt_exported_name, __gss_c_nt_export_name_oid_desc);
OID(gss_nt_krb5_name, __gss_krb5_nt_principal_name_oid_desc);
OID(gss_nt_krb5_principal, __gss_krb5_nt_principal_oid_desc);
OID(gss_nt_machine_uid_name, __gss_c_nt_machine_uid_name_oid_desc);
OID(gss_nt_service_name, __gss_c_nt_hostbased_service_oid_desc);
OID(gss_nt_service_name_v2, __gss_c_nt_hostbased_service_oid_desc);
OID(gss_nt_string_uid_name, __gss_c_nt_string_uid_name_oid_desc);
OID(gss_nt_user_name, __gss_c_nt_user_name_oid_desc);
