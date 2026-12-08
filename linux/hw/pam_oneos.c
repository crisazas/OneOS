/* OneOS Linux: Knox-KDP-safe PAM auth module (pam_oneos.so).
 * Verifies user passwords via org.oneos.Hardware.VerifyPassword over system D-Bus
 * instead of executing SUID-root /usr/bin/unix_chkpwd (which panics Samsung Knox KDP). */
#define _GNU_SOURCE
#include <security/pam_ext.h>
#include <security/pam_modules.h>
#include <systemd/sd-bus.h>
#include <stdlib.h>
#include <string.h>

PAM_EXTERN int pam_sm_authenticate(pam_handle_t *pamh, int flags, int argc, const char **argv) {
    (void)flags; (void)argc; (void)argv;
    const char *user = NULL;
    if (pam_get_user(pamh, &user, NULL) != PAM_SUCCESS || !user || !user[0])
        return PAM_USER_UNKNOWN;

    const char *pass = NULL;
    if (pam_get_authtok(pamh, PAM_AUTHTOK, &pass, NULL) != PAM_SUCCESS || !pass)
        return PAM_AUTH_ERR;

    setenv("DBUS_SYSTEM_BUS_ADDRESS", "unix:path=/run/dbus/system_bus_socket", 0);
    sd_bus *bus = NULL;
    if (sd_bus_open_system(&bus) < 0)
        return PAM_AUTHINFO_UNAVAIL;

    sd_bus_error err = SD_BUS_ERROR_NULL;
    sd_bus_message *rep = NULL;
    int ok = 0;
    int r = sd_bus_call_method(bus, "org.oneos.Hardware", "/org/oneos/Hardware",
                               "org.oneos.Hardware", "VerifyPassword",
                               &err, &rep, "ss", user, pass);
    if (r >= 0 && rep)
        sd_bus_message_read(rep, "b", &ok);

    sd_bus_error_free(&err);
    if (rep) sd_bus_message_unref(rep);
    sd_bus_flush_close_unref(bus);
    return (r >= 0 && ok) ? PAM_SUCCESS : PAM_AUTH_ERR;
}

PAM_EXTERN int pam_sm_setcred(pam_handle_t *pamh, int flags, int argc, const char **argv) {
    (void)pamh; (void)flags; (void)argc; (void)argv;
    return PAM_SUCCESS;
}
