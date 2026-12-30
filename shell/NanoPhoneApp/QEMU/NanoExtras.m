/* NanoExtras.m -- ARC companion for NanoExtras.h. The work lives in the
 * SharedSubsystem modern_*.m files; this file exists so the Swift sheet has
 * one place to import. */
#import "NanoExtras.h"
#import "mic.h"

int nano_extras_mic_on(void) { return nano_mic_enabled() ? 1 : 0; }
