#include <stdint.h>

// LIVE555 GroupsockHelper.hh exports this IPv4 address in network byte order.
// MobileVLCKit 3.7.5 includes the symbol in both device and simulator binaries.
extern uint32_t ReceivingInterfaceAddr;
