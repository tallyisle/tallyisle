#include <dlfcn.h>
#include <stdint.h>
#include <string.h>

#include <vector>

#include "my_application.h"
#include "reminder_bridge.h"

namespace {

using EGLDisplay = void*;
using EGLConfig = void*;
using EGLint = int32_t;
using EGLBoolean = unsigned int;
using EGLenum = unsigned int;

constexpr EGLBoolean EGL_FALSE = 0;
constexpr EGLBoolean EGL_TRUE = 1;
constexpr EGLint EGL_NONE = 0x3038;
constexpr EGLint EGL_RENDERABLE_TYPE = 0x3040;
constexpr EGLint EGL_OPENGL_ES2_BIT = 0x0004;
constexpr EGLint EGL_OPENGL_BIT = 0x0008;
constexpr EGLenum EGL_OPENGL_API = 0x30A2;

using EglChooseConfigFn = EGLBoolean (*)(EGLDisplay dpy,
                                         const EGLint* attrib_list,
                                         EGLConfig* configs,
                                         EGLint config_size,
                                         EGLint* num_config);
using EglQueryApiFn = EGLenum (*)();

static_assert(sizeof(EglChooseConfigFn) == sizeof(void*),
              "EglChooseConfigFn must match void* size for dlsym interposition");
static_assert(sizeof(EglQueryApiFn) == sizeof(void*),
              "EglQueryApiFn must match void* size for dlsym lookup");

void* g_epoxy_choose_config_slot = nullptr;
EglChooseConfigFn g_libegl_choose_config = nullptr;
EglChooseConfigFn g_orig_epoxy_choose_config = nullptr;
EglQueryApiFn g_egl_query_api = nullptr;

EGLBoolean shim_egl_choose_config(EGLDisplay dpy,
                                  const EGLint* attrib_list,
                                  EGLConfig* configs,
                                  EGLint config_size,
                                  EGLint* num_config);

EGLBoolean invoke_real_egl_choose_config(EGLDisplay dpy,
                                         const EGLint* attrib_list,
                                         EGLConfig* configs,
                                         EGLint config_size,
                                         EGLint* num_config) {
  if (g_libegl_choose_config != nullptr) {
    return g_libegl_choose_config(dpy, attrib_list, configs, config_size,
                                  num_config);
  }
  if (g_orig_epoxy_choose_config != nullptr &&
      g_orig_epoxy_choose_config != &shim_egl_choose_config) {
    const EGLBoolean result = g_orig_epoxy_choose_config(
        dpy, attrib_list, configs, config_size, num_config);
    if (g_epoxy_choose_config_slot != nullptr) {
      EglChooseConfigFn current_slot_fn = nullptr;
      memcpy(&current_slot_fn, g_epoxy_choose_config_slot,
             sizeof(current_slot_fn));
      if (current_slot_fn != nullptr &&
          current_slot_fn != &shim_egl_choose_config) {
        g_libegl_choose_config = current_slot_fn;
        EglChooseConfigFn shim_fn = &shim_egl_choose_config;
        memcpy(g_epoxy_choose_config_slot, &shim_fn, sizeof(shim_fn));
      }
    }
    return result;
  }
  return EGL_FALSE;
}

EGLBoolean shim_egl_choose_config(EGLDisplay dpy,
                                  const EGLint* attrib_list,
                                  EGLConfig* configs,
                                  EGLint config_size,
                                  EGLint* num_config) {
  EGLBoolean ok = invoke_real_egl_choose_config(dpy, attrib_list, configs,
                                                config_size, num_config);
  if (ok == EGL_TRUE && (num_config == nullptr || *num_config > 0)) {
    return ok;
  }

  bool has_renderable_type = false;
  std::vector<EGLint> base_attribs;
  if (attrib_list != nullptr) {
    for (size_t i = 0; attrib_list[i] != EGL_NONE; i += 2) {
      if (attrib_list[i] == EGL_RENDERABLE_TYPE) {
        has_renderable_type = true;
        break;
      }
      base_attribs.push_back(attrib_list[i]);
      base_attribs.push_back(attrib_list[i + 1]);
    }
  }

  if (has_renderable_type) {
    return ok;
  }

  const EGLenum current_api =
      g_egl_query_api != nullptr ? g_egl_query_api() : 0;
  const EGLint candidate_bits[2] = {
      current_api == EGL_OPENGL_API ? EGL_OPENGL_BIT : EGL_OPENGL_ES2_BIT,
      current_api == EGL_OPENGL_API ? EGL_OPENGL_ES2_BIT : EGL_OPENGL_BIT,
  };

  for (size_t idx = 0; idx < 2; ++idx) {
    std::vector<EGLint> patched_attribs = base_attribs;
    patched_attribs.reserve(base_attribs.size() + 3);
    patched_attribs.push_back(EGL_RENDERABLE_TYPE);
    patched_attribs.push_back(candidate_bits[idx]);
    patched_attribs.push_back(EGL_NONE);

    ok = invoke_real_egl_choose_config(dpy, patched_attribs.data(), configs,
                                       config_size, num_config);
    if (ok == EGL_TRUE && num_config != nullptr && *num_config > 0) {
      return ok;
    }
  }

  return ok;
}

void install_epoxy_egl_choose_config_shim() {
  void* epoxy_handle = dlopen("libepoxy.so.0", RTLD_LAZY | RTLD_GLOBAL);
  void* egl_handle = dlopen("libEGL.so.1", RTLD_LAZY | RTLD_LOCAL);

  if (egl_handle != nullptr) {
    void* choose_sym = dlsym(egl_handle, "eglChooseConfig");
    if (choose_sym != nullptr) {
      memcpy(&g_libegl_choose_config, &choose_sym,
             sizeof(g_libegl_choose_config));
    }
    void* query_sym = dlsym(egl_handle, "eglQueryAPI");
    if (query_sym != nullptr) {
      memcpy(&g_egl_query_api, &query_sym, sizeof(g_egl_query_api));
    }
  }

  void* epoxy_slot =
      dlsym(epoxy_handle != nullptr ? epoxy_handle : RTLD_DEFAULT,
            "epoxy_eglChooseConfig");
  if (epoxy_slot == nullptr) {
    return;
  }

  EglChooseConfigFn orig_fn = nullptr;
  memcpy(&orig_fn, epoxy_slot, sizeof(orig_fn));
  if (orig_fn != nullptr && orig_fn != &shim_egl_choose_config) {
    g_orig_epoxy_choose_config = orig_fn;
  } else if (g_orig_epoxy_choose_config == nullptr) {
    g_orig_epoxy_choose_config = g_libegl_choose_config;
  }

  if (g_libegl_choose_config == nullptr &&
      g_orig_epoxy_choose_config == nullptr) {
    return;
  }

  g_epoxy_choose_config_slot = epoxy_slot;
  EglChooseConfigFn shim_fn = &shim_egl_choose_config;
  memcpy(epoxy_slot, &shim_fn, sizeof(shim_fn));
}

gboolean is_gnome_desktop() {
  const gchar* kde_session = g_getenv("KDE_FULL_SESSION");
  if (kde_session != nullptr && kde_session[0] != '\0' &&
      g_ascii_strcasecmp(kde_session, "false") != 0 &&
      g_strcmp0(kde_session, "0") != 0) {
    return FALSE;
  }

  const gchar* xdg_desktop = g_getenv("XDG_CURRENT_DESKTOP");
  if (xdg_desktop != nullptr && xdg_desktop[0] != '\0') {
    g_autofree gchar* lower = g_ascii_strdown(xdg_desktop, -1);
    return strstr(lower, "gnome") != nullptr;
  }

  const gchar* desktop_session = g_getenv("DESKTOP_SESSION");
  if (desktop_session != nullptr && desktop_session[0] != '\0') {
    g_autofree gchar* lower = g_ascii_strdown(desktop_session, -1);
    return strstr(lower, "gnome") != nullptr ||
           g_strcmp0(lower, "ubuntu") == 0;
  }

  return FALSE;
}

}  // namespace

int main(int argc, char** argv) {
  for (int i = 1; i < argc; ++i) {
    if (argv[i] != nullptr && strcmp(argv[i], "--fire-due-reminders") == 0) {
      return tallyisle_fire_due_reminders();
    }
  }

  // Ensure FlOpenGLManager gets a valid EGLConfig on Mesa / Freedesktop 26.08+
  // native Wayland when eglChooseConfig is called without EGL_RENDERABLE_TYPE.
  install_epoxy_egl_choose_config_shim();

  // Route GtkFileChooserNative (file_selector_linux) through xdg-desktop-portal
  // on KDE Plasma and other non-GNOME desktops so users get native Dolphin/Qt
  // file dialogs unless GTK_USE_PORTAL was explicitly configured.
  if (g_getenv("GTK_USE_PORTAL") == nullptr && !is_gnome_desktop()) {
    g_setenv("GTK_USE_PORTAL", "1", FALSE);
  }

  g_autoptr(MyApplication) app = my_application_new();
  return g_application_run(G_APPLICATION(app), argc, argv);
}
