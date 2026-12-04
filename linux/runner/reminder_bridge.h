#ifndef FLUTTER_MY_APPLICATION_REMINDER_BRIDGE_H_
#define FLUTTER_MY_APPLICATION_REMINDER_BRIDGE_H_

#include <flutter_linux/flutter_linux.h>

typedef struct _TallyIsleReminderBridge TallyIsleReminderBridge;

// Creates and attaches the `com.tallyisle/reminders` MethodChannel handler to
// `messenger`, and schedules an in-process check timer alongside the user
// systemd timer.
TallyIsleReminderBridge* tallyisle_reminder_bridge_new(
    FlBinaryMessenger* messenger);

// Detaches the MethodChannel handler and frees `bridge`.
void tallyisle_reminder_bridge_free(TallyIsleReminderBridge* bridge);

// Headless CLI entrypoint for `--fire-due-reminders`: delivers any due
// notifications over session D-Bus (`org.freedesktop.Notifications.Notify`),
// marks one-shot reminders fired / advances daily reminders, updates the user
// systemd timer for the next due timestamp, and returns `0`.
int tallyisle_fire_due_reminders();

#endif  // FLUTTER_MY_APPLICATION_REMINDER_BRIDGE_H_
