#ifndef FLUTTER_SPEECH_BRIDGE_H_
#define FLUTTER_SPEECH_BRIDGE_H_

#include <flutter_linux/flutter_linux.h>

G_BEGIN_DECLS

typedef struct _SpeechBridge SpeechBridge;

// Creates and attaches the `com.tallyisle/speech` MethodChannel handler.
// Supports cross-desktop `16kHz 16-bit mono WAV` capture via PipeWire /
// PulseAudio / ALSA CLI tools (`pw-record`, `parecord`, `arecord`).
SpeechBridge* speech_bridge_new(FlBinaryMessenger* messenger);

// Cancels any active recording subprocess, unlinks temp files, and frees state.
void speech_bridge_free(SpeechBridge* self);

G_END_DECLS

#endif  // FLUTTER_SPEECH_BRIDGE_H_
