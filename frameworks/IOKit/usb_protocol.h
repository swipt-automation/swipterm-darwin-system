// What programs of a container and its host exchange over the connection that swipterm_usb_connect returns.
// SwiptermKit has this file at Darwin/shared, and swipterm-darwin-system at frameworks/IOKit. The copies are equal.
#pragma once

#include <stdint.h>

// Precedes every message, which has `size` more bytes. A reply repeats the kind and the identifier of its request.
typedef struct {
    uint32_t kind;
    uint32_t size;
    uint64_t id;
} usb_message;

typedef enum : uint32_t {
    // A usb_device_info. The host repeats the message for a device when its configuration changed.
    USB_ATTACHED,
    // The device that `id` names is gone.
    USB_DETACHED,

    // Asks for a USB_ATTACHED for each device, which the reply without content follows, and for all changes since.
    USB_WATCH,
    // The replies to those that follow are an IOReturn, except for the ones to USB_SUBMIT and USB_SERIAL_CONTROL.
    USB_OPEN,
    USB_CLOSE,
    USB_SUBMIT,
    USB_ABORT,
    USB_CLEAR_STALL,
    USB_SET_CONFIGURATION,
    USB_SET_ALTERNATE,
    USB_RESET,
    // Keeps the serial port of a terminal number open until the connection ends. The reply is an error number.
    USB_SERIAL_OPEN,
    // A usb_serial_control. The reply is a usb_serial_state.
    USB_SERIAL_CONTROL,
} usb_message_kind;

typedef struct {
    // Never names another device again.
    uint32_t device;
    uint32_t location;
    uint64_t session;
    uint8_t address;
    // One of kUSBDeviceSpeed*.
    uint8_t speed;
    // The value of the current configuration, or 0.
    uint8_t configuration;
    uint8_t serial_count;
    uint8_t descriptor[18];
    // What follows: all configuration descriptors, then a byte with its index and the UTF-8 text of each string
    // descriptor, then a usb_serial_info for each serial port.
    uint32_t configurations_size;
    uint32_t strings_size;
} usb_device_info;

typedef struct {
    uint8_t interface;
    // The name of the devices is the prefix cu. or tty., the base name and the suffix.
    char base[16];
    char suffix[80];
} usb_serial_info;

enum { USB_WHOLE_DEVICE = 0xFF };

typedef struct {
    uint32_t device;
    // The choice of the process. Each owner has the interface to itself.
    uint32_t owner;
    uint8_t interface;
} usb_claim;

typedef struct {
    uint32_t device;
    // The address with the direction, or 0 for the default pipe.
    uint8_t endpoint;
    uint8_t setup[8];
    uint32_t length;
    // In milliseconds, or 0.
    uint32_t timeout;
    // The number of isochronous packets, whose lengths follow. The data to send comes last.
    uint32_t packet_count;
} usb_submit;

typedef struct {
    int32_t status;
    uint32_t length;
    uint32_t packet_count;
    // What follows: the received data, without gaps between packets, and a usb_packet for each packet.
} usb_completion;

typedef struct {
    uint32_t length;
    int32_t status;
} usb_packet;

typedef struct {
    uint32_t device;
    uint8_t endpoint;
} usb_pipe;

typedef struct {
    uint32_t device;
    uint8_t configuration;
} usb_configure;

typedef struct {
    uint32_t device;
    uint8_t interface;
    uint8_t alternate;
} usb_alternate;

typedef struct {
    uint32_t device;
    // Whether the device appears as a new one afterwards.
    bool reenumerate;
} usb_reset;

typedef enum : uint32_t {
    // The attributes of the terminal changed.
    USB_SERIAL_ATTRIBUTES,
    // Sets and clears TIOCM_DTR and TIOCM_RTS.
    USB_SERIAL_LINES,
    // Starts to send a break, or stops with `set` 0.
    USB_SERIAL_BREAK,
    USB_SERIAL_DRAIN,
    // `set` consists of FREAD and FWRITE.
    USB_SERIAL_FLUSH,
    USB_SERIAL_STATE,
} usb_serial_action;

typedef struct {
    uint32_t terminal;
    usb_serial_action action;
    uint32_t set;
    uint32_t clear;
} usb_serial_control;

typedef struct {
    // An error number.
    int32_t error;
    // The TIOCM_* bits of the port.
    uint32_t lines;
} usb_serial_state;
