/* Test-only ERTS busy-port oracle. Never linked into the encoder or a package. */
#include <erl_driver.h>
#include <stdio.h>
#include <string.h>

typedef struct { ErlDrvPort port; unsigned long commands; } State;

static ErlDrvData start(ErlDrvPort port, char *command) {
    (void)command;
    State *state = driver_alloc(sizeof(*state));
    if (!state) return ERL_DRV_ERROR_GENERAL;
    state->port = port;
    state->commands = 0;
    return (ErlDrvData)state;
}

static void stop(ErlDrvData data) { driver_free((State *)data); }

static void output(ErlDrvData data, char *bytes, ErlDrvSizeT length) {
    State *state = (State *)data;
    state->commands++;
    driver_output(state->port, bytes, length);
}

static ErlDrvSSizeT control(ErlDrvData data, unsigned int operation,
                           char *buffer, ErlDrvSizeT length,
                           char **result, ErlDrvSizeT capacity) {
    (void)buffer;
    (void)length;
    State *state = (State *)data;
    if (operation == 0) set_busy_port(state->port, 1);
    else if (operation == 1) set_busy_port(state->port, 0);
    else if (operation != 2) return -1;
    char count[32];
    int size = snprintf(count, sizeof(count), "%lu", state->commands);
    if (size < 0 || (size_t)size >= sizeof(count)) return -1;
    if (capacity < (ErlDrvSizeT)size) {
        *result = driver_alloc((ErlDrvSizeT)size);
        if (!*result) return -1;
    }
    memcpy(*result, count, (size_t)size);
    return size;
}

static ErlDrvEntry entry = {
    .start = start,
    .stop = stop,
    .output = output,
    .driver_name = "medex_busy",
    .control = control,
    .extended_marker = ERL_DRV_EXTENDED_MARKER,
    .major_version = ERL_DRV_EXTENDED_MAJOR_VERSION,
    .minor_version = ERL_DRV_EXTENDED_MINOR_VERSION,
    .driver_flags = ERL_DRV_FLAG_USE_PORT_LOCKING
};

DRIVER_INIT(medex_busy) { return &entry; }
