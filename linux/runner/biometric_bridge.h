#ifndef FLUTTER_BIOMETRIC_BRIDGE_H_
#define FLUTTER_BIOMETRIC_BRIDGE_H_

#include <flutter_linux/flutter_linux.h>
#include <gtk/gtk.h>

G_BEGIN_DECLS

typedef struct _BiometricBridge BiometricBridge;

// Creates and attaches the `com.tallyisle/biometrics` MethodChannel handler,
// backed by pure asynchronous GLib/GIO `GDBus` calls to `net.reactivated.Fprint`
// (`fprintd`) on the system bus with zero GTK main-thread blocking.
BiometricBridge* biometric_bridge_new(FlBinaryMessenger* messenger,
                                      GtkWindow* window);

// Cancels any active fingerprint verification session (`VerifyStop` +
// `Release`), disconnects window state signals, detaches the channel, and frees
// bridge state.
void biometric_bridge_free(BiometricBridge* self);

G_END_DECLS

#endif  // FLUTTER_BIOMETRIC_BRIDGE_H_
