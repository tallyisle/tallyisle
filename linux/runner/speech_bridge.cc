#include "speech_bridge.h"

#include <glib.h>
#include <glib/gstdio.h>
#include <signal.h>
#include <stdint.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <unistd.h>

struct _SpeechBridge {
  FlMethodChannel* channel;
  GPid child_pid;
  guint child_watch_id;
  guint max_duration_timer_id;
  gboolean recording;
  gchar* temp_dir_path;
  gchar* temp_wav_path;
};

namespace {

constexpr const gchar* kSpeechChannelName = "com.tallyisle/speech";

enum class RecorderBackend {
  kNone,
  kPwRecord,
  kPaRecord,
  kARecord,
};

RecorderBackend ResolveRecorderBackend(gchar** out_exe_path) {
  if (out_exe_path != nullptr) {
    *out_exe_path = nullptr;
  }
  gchar* pw = g_find_program_in_path("pw-record");
  if (pw != nullptr) {
    if (out_exe_path != nullptr) {
      *out_exe_path = pw;
    } else {
      g_free(pw);
    }
    return RecorderBackend::kPwRecord;
  }
  gchar* pa = g_find_program_in_path("parecord");
  if (pa != nullptr) {
    if (out_exe_path != nullptr) {
      *out_exe_path = pa;
    } else {
      g_free(pa);
    }
    return RecorderBackend::kPaRecord;
  }
  gchar* al = g_find_program_in_path("arecord");
  if (al != nullptr) {
    if (out_exe_path != nullptr) {
      *out_exe_path = al;
    } else {
      g_free(al);
    }
    return RecorderBackend::kARecord;
  }
  return RecorderBackend::kNone;
}

uint32_t ReadU32LE(const uint8_t* src) {
  return static_cast<uint32_t>(src[0]) |
         (static_cast<uint32_t>(src[1]) << 8) |
         (static_cast<uint32_t>(src[2]) << 16) |
         (static_cast<uint32_t>(src[3]) << 24);
}

void WriteU32LE(uint8_t* dst, uint32_t value) {
  dst[0] = static_cast<uint8_t>(value & 0xFFu);
  dst[1] = static_cast<uint8_t>((value >> 8) & 0xFFu);
  dst[2] = static_cast<uint8_t>((value >> 16) & 0xFFu);
  dst[3] = static_cast<uint8_t>((value >> 24) & 0xFFu);
}

// Dynamically scans RIFF/WAVE chunks (handling PipeWire LIST/PEAK chunks before
// "data"), patches both RIFF and data chunk sizes on SIGINT-terminated files,
// and returns the actual PCM byte length in the "data" chunk (`P2-1.2`).
gsize PatchRiffWavSizesIfNeeded(uint8_t* bytes, gsize len) {
  if (bytes == nullptr || len < 44) {
    return 0;
  }
  if (memcmp(bytes, "RIFF", 4) != 0 || memcmp(bytes + 8, "WAVE", 4) != 0) {
    return 0;
  }
  const uint32_t riff_size = static_cast<uint32_t>(len - 8);
  WriteU32LE(bytes + 4, riff_size);

  gsize offset = 12;
  while (offset + 8 <= len) {
    if (memcmp(bytes + offset, "data", 4) == 0) {
      const gsize actual_data_bytes = len - (offset + 8);
      WriteU32LE(bytes + offset + 4, static_cast<uint32_t>(actual_data_bytes));
      return actual_data_bytes;
    }
    const uint32_t chunk_size = ReadU32LE(bytes + offset + 4);
    const gsize padded =
        static_cast<gsize>(chunk_size) + static_cast<gsize>(chunk_size & 1u);
    if (padded > len - (offset + 8)) {
      break;
    }
    offset += 8 + padded;
  }
  return 0;
}

gboolean HasLikelyLinuxAudioInput() {
  gchar* pcm_info = nullptr;
  gsize pcm_len = 0;
  if (g_file_get_contents("/proc/asound/pcm", &pcm_info, &pcm_len, nullptr)) {
    const gboolean has_capture =
        pcm_info != nullptr && strstr(pcm_info, "capture") != nullptr;
    g_free(pcm_info);
    if (has_capture) {
      return TRUE;
    }
    // In PulseAudio / PipeWire virtual sessions, PULSE_SERVER may still
    // provide a capture source even without an ALSA capture card.
    if (g_getenv("PULSE_SERVER") != nullptr) {
      return TRUE;
    }
    return FALSE;
  }
  return TRUE;
}

void ClearActiveTimersAndWatches(SpeechBridge* self) {
  if (self->child_watch_id != 0) {
    g_source_remove(self->child_watch_id);
    self->child_watch_id = 0;
  }
  if (self->max_duration_timer_id != 0) {
    g_source_remove(self->max_duration_timer_id);
    self->max_duration_timer_id = 0;
  }
}

void StopSubprocessAndReap(SpeechBridge* self) {
  ClearActiveTimersAndWatches(self);
  if (self->child_pid <= 0) {
    self->recording = FALSE;
    return;
  }
  const GPid pid = self->child_pid;
  self->recording = FALSE;
  self->child_pid = 0;

  kill(pid, SIGINT);
  int status = 0;
  gboolean exited = FALSE;
  for (int i = 0; i < 16; ++i) {
    const pid_t waited = waitpid(pid, &status, WNOHANG);
    if (waited == pid || waited < 0) {
      exited = TRUE;
      break;
    }
    g_usleep(5 * 1000);
  }
  if (!exited) {
    kill(pid, SIGTERM);
    for (int i = 0; i < 10; ++i) {
      const pid_t waited = waitpid(pid, &status, WNOHANG);
      if (waited == pid || waited < 0) {
        exited = TRUE;
        break;
      }
      g_usleep(5 * 1000);
    }
  }
  if (!exited) {
    kill(pid, SIGKILL);
    waitpid(pid, &status, 0);
  }
  g_spawn_close_pid(pid);
}

void CleanupTempFile(SpeechBridge* self) {
  if (self->temp_wav_path != nullptr) {
    g_unlink(self->temp_wav_path);
    g_free(self->temp_wav_path);
    self->temp_wav_path = nullptr;
  }
  if (self->temp_dir_path != nullptr) {
    g_rmdir(self->temp_dir_path);
    g_free(self->temp_dir_path);
    self->temp_dir_path = nullptr;
  }
}

void OnChildWatchExit(GPid pid, gint status, gpointer user_data) {
  auto* self = static_cast<SpeechBridge*>(user_data);
  self->child_watch_id = 0;
  if (self->max_duration_timer_id != 0) {
    g_source_remove(self->max_duration_timer_id);
    self->max_duration_timer_id = 0;
  }
  g_spawn_close_pid(pid);
  if (self->child_pid == pid) {
    self->child_pid = 0;
    const gboolean was_recording = self->recording;
    self->recording = FALSE;
    if (was_recording && status != 0 && self->channel != nullptr) {
      g_autoptr(FlValue) err_map = fl_value_new_map();
      fl_value_set_string_take(err_map, "code",
                               fl_value_new_string("NO_DEVICE"));
      fl_value_set_string_take(
          err_map, "message",
          fl_value_new_string("麦克风采音进程异常退出，请检查音频输入设备"));
      fl_method_channel_invoke_method(self->channel, "onSpeechError", err_map,
                                      nullptr, nullptr, nullptr);
    }
  }
}

gboolean OnMaxDurationTimeout(gpointer user_data) {
  auto* self = static_cast<SpeechBridge*>(user_data);
  self->max_duration_timer_id = 0;
  StopSubprocessAndReap(self);
  return G_SOURCE_REMOVE;
}

FlMethodResponse* HandleGetCapability() {
  g_autoptr(FlValue) map = fl_value_new_map();
  fl_value_set_string_take(map, "supported", fl_value_new_bool(FALSE));
  fl_value_set_string_take(map, "permissionGranted", fl_value_new_bool(FALSE));
  fl_value_set_string_take(map, "offlineAvailable", fl_value_new_bool(FALSE));
  fl_value_set_string_take(
      map, "statusLabel",
      fl_value_new_string("当前平台支持配置自定义语音接口"));
  return FL_METHOD_RESPONSE(fl_method_success_response_new(map));
}

FlMethodResponse* HandleGetWavCapability() {
  const RecorderBackend backend = ResolveRecorderBackend(nullptr);
  const gboolean has_tool = backend != RecorderBackend::kNone;
  const gboolean has_input = has_tool && HasLikelyLinuxAudioInput();
  g_autoptr(FlValue) map = fl_value_new_map();
  fl_value_set_string_take(map, "supported", fl_value_new_bool(has_input));
  fl_value_set_string_take(map, "permissionGranted",
                           fl_value_new_bool(has_input));
  const gchar* label = !has_tool
                           ? "未检测到录音工具（需安装 pipewire / pulseaudio-utils / alsa-utils）"
                           : (has_input ? "麦克风录音就绪" : "未检测到可用的音频输入设备");
  fl_value_set_string_take(map, "statusLabel", fl_value_new_string(label));
  return FL_METHOD_RESPONSE(fl_method_success_response_new(map));
}

FlMethodResponse* HandleStartWavRecording(SpeechBridge* self) {
  StopSubprocessAndReap(self);
  CleanupTempFile(self);

  g_autofree gchar* exe_path = nullptr;
  const RecorderBackend backend = ResolveRecorderBackend(&exe_path);
  if (backend == RecorderBackend::kNone || exe_path == nullptr) {
    return FL_METHOD_RESPONSE(fl_method_error_response_new(
        "UNSUPPORTED",
        "未找到系统录音命令（pw-record / parecord / arecord）", nullptr));
  }
  if (!HasLikelyLinuxAudioInput()) {
    return FL_METHOD_RESPONSE(fl_method_error_response_new(
        "NO_DEVICE", "未检测到可用的音频输入设备，请连接麦克风后重试", nullptr));
  }

  const gchar* base_runtime = g_get_user_runtime_dir();
  const gchar* parent_dir =
      (base_runtime != nullptr && g_file_test(base_runtime, G_FILE_TEST_IS_DIR))
          ? base_runtime
          : g_get_tmp_dir();
  gchar* dir_tmpl =
      g_build_filename(parent_dir, "tallyisle_speech_XXXXXX", nullptr);
  gchar* private_dir = g_mkdtemp_full(dir_tmpl, 0700);
  if (private_dir == nullptr) {
    g_free(dir_tmpl);
    return FL_METHOD_RESPONSE(fl_method_error_response_new(
        "AUDIO_INIT_FAILED", "无法创建受保护的临时录音目录", nullptr));
  }
  (void)g_chmod(private_dir, 0700);
  gchar* temp_path = g_build_filename(private_dir, "capture.wav", nullptr);

  GPtrArray* argv_arr = g_ptr_array_new();
  g_ptr_array_add(argv_arr, exe_path);
  if (backend == RecorderBackend::kPwRecord) {
    g_ptr_array_add(argv_arr, const_cast<gchar*>("--rate=16000"));
    g_ptr_array_add(argv_arr, const_cast<gchar*>("--channels=1"));
    g_ptr_array_add(argv_arr, const_cast<gchar*>("--format=s16"));
    g_ptr_array_add(argv_arr, temp_path);
  } else if (backend == RecorderBackend::kPaRecord) {
    g_ptr_array_add(argv_arr, const_cast<gchar*>("--rate=16000"));
    g_ptr_array_add(argv_arr, const_cast<gchar*>("--channels=1"));
    g_ptr_array_add(argv_arr, const_cast<gchar*>("--format=s16le"));
    g_ptr_array_add(argv_arr, const_cast<gchar*>("--file-format=wav"));
    g_ptr_array_add(argv_arr, temp_path);
  } else {
    g_ptr_array_add(argv_arr, const_cast<gchar*>("-q"));
    g_ptr_array_add(argv_arr, const_cast<gchar*>("-d"));
    g_ptr_array_add(argv_arr, const_cast<gchar*>("60"));
    g_ptr_array_add(argv_arr, const_cast<gchar*>("-f"));
    g_ptr_array_add(argv_arr, const_cast<gchar*>("S16_LE"));
    g_ptr_array_add(argv_arr, const_cast<gchar*>("-r"));
    g_ptr_array_add(argv_arr, const_cast<gchar*>("16000"));
    g_ptr_array_add(argv_arr, const_cast<gchar*>("-c"));
    g_ptr_array_add(argv_arr, const_cast<gchar*>("1"));
    g_ptr_array_add(argv_arr, const_cast<gchar*>("-t"));
    g_ptr_array_add(argv_arr, const_cast<gchar*>("wav"));
    g_ptr_array_add(argv_arr, temp_path);
  }
  g_ptr_array_add(argv_arr, nullptr);

  GPid child_pid = 0;
  g_autoptr(GError) spawn_error = nullptr;
  const gboolean spawned = g_spawn_async(
      nullptr, reinterpret_cast<gchar**>(argv_arr->pdata), nullptr,
      static_cast<GSpawnFlags>(G_SPAWN_DO_NOT_REAP_CHILD |
                               G_SPAWN_STDOUT_TO_DEV_NULL |
                               G_SPAWN_STDERR_TO_DEV_NULL),
      [](gpointer) { umask(0077); }, nullptr, &child_pid, &spawn_error);
  g_ptr_array_free(argv_arr, TRUE);

  if (!spawned) {
    g_unlink(temp_path);
    g_free(temp_path);
    g_rmdir(private_dir);
    g_free(private_dir);
    return FL_METHOD_RESPONSE(fl_method_error_response_new(
        "AUDIO_START_FAILED",
        spawn_error != nullptr ? spawn_error->message : "无法启动麦克风录音进程",
        nullptr));
  }

  // Check if the recorder exited immediately (e.g. missing default capture source).
  g_usleep(20 * 1000);
  int early_status = 0;
  const pid_t early_waited = waitpid(child_pid, &early_status, WNOHANG);
  if (early_waited == child_pid || early_waited < 0) {
    g_spawn_close_pid(child_pid);
    g_unlink(temp_path);
    g_free(temp_path);
    g_rmdir(private_dir);
    g_free(private_dir);
    return FL_METHOD_RESPONSE(fl_method_error_response_new(
        "NO_DEVICE", "无法打开麦克风录音设备，请检查系统输入设备配置", nullptr));
  }

  self->child_pid = child_pid;
  self->recording = TRUE;
  self->temp_dir_path = private_dir;
  self->temp_wav_path = temp_path;
  self->child_watch_id = g_child_watch_add(child_pid, OnChildWatchExit, self);
  self->max_duration_timer_id =
      g_timeout_add_seconds(60, OnMaxDurationTimeout, self);

  g_autoptr(FlValue) ok_val = fl_value_new_bool(TRUE);
  return FL_METHOD_RESPONSE(fl_method_success_response_new(ok_val));
}

FlMethodResponse* HandleStopWavRecording(SpeechBridge* self) {
  StopSubprocessAndReap(self);
  if (self->temp_wav_path == nullptr) {
    return FL_METHOD_RESPONSE(fl_method_error_response_new(
        "NOT_RECORDING", "当前没有进行中的录音", nullptr));
  }

  (void)g_chmod(self->temp_wav_path, 0600);
  gchar* contents = nullptr;
  gsize length = 0;
  g_autoptr(GError) read_error = nullptr;
  const gboolean read_ok =
      g_file_get_contents(self->temp_wav_path, &contents, &length, &read_error);
  CleanupTempFile(self);

  if (!read_ok || contents == nullptr || length <= 44) {
    g_free(contents);
    return FL_METHOD_RESPONSE(fl_method_error_response_new(
        "EMPTY_AUDIO", "未采集到有效语音，请检查系统麦克风输入音量后重试",
        nullptr));
  }

  auto* raw_bytes = reinterpret_cast<uint8_t*>(contents);
  const gsize pcm_data_bytes = PatchRiffWavSizesIfNeeded(raw_bytes, length);
  if (pcm_data_bytes < 3200) {
    g_free(contents);
    return FL_METHOD_RESPONSE(fl_method_error_response_new(
        "EMPTY_AUDIO", "未采集到有效语音，请按住说话稍长一些", nullptr));
  }
  g_autoptr(FlValue) wav_val = fl_value_new_uint8_list(raw_bytes, length);
  g_free(contents);
  return FL_METHOD_RESPONSE(fl_method_success_response_new(wav_val));
}

void OnMethodCall(FlMethodChannel* channel, FlMethodCall* method_call,
                  gpointer user_data) {
  (void)channel;
  auto* self = static_cast<SpeechBridge*>(user_data);
  const gchar* method = fl_method_call_get_name(method_call);
  g_autoptr(FlMethodResponse) response = nullptr;

  if (g_strcmp0(method, "getCapability") == 0) {
    response = HandleGetCapability();
  } else if (g_strcmp0(method, "startListening") == 0) {
    response = FL_METHOD_RESPONSE(fl_method_error_response_new(
        "UNSUPPORTED",
        "Linux 请在智能识别引擎设置中配置自定义语音接口后使用语音记账",
        nullptr));
  } else if (g_strcmp0(method, "stopListening") == 0 ||
             g_strcmp0(method, "cancelListening") == 0) {
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
  } else if (g_strcmp0(method, "getWavCaptureCapability") == 0) {
    response = HandleGetWavCapability();
  } else if (g_strcmp0(method, "startWavRecording") == 0) {
    response = HandleStartWavRecording(self);
  } else if (g_strcmp0(method, "stopWavRecording") == 0) {
    response = HandleStopWavRecording(self);
  } else if (g_strcmp0(method, "cancelWavRecording") == 0) {
    StopSubprocessAndReap(self);
    CleanupTempFile(self);
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
  } else {
    response = FL_METHOD_RESPONSE(fl_method_not_implemented_response_new());
  }

  g_autoptr(GError) error = nullptr;
  if (!fl_method_call_respond(method_call, response, &error)) {
    g_warning("Failed to respond on speech channel: %s",
              error != nullptr ? error->message : "unknown");
  }
}

}  // namespace

SpeechBridge* speech_bridge_new(FlBinaryMessenger* messenger) {
  if (messenger == nullptr) {
    return nullptr;
  }
  auto* self = g_new0(SpeechBridge, 1);
  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  self->channel = fl_method_channel_new(messenger, kSpeechChannelName,
                                        FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(self->channel, OnMethodCall, self,
                                            nullptr);
  return self;
}

void speech_bridge_free(SpeechBridge* self) {
  if (self == nullptr) {
    return;
  }
  if (self->channel != nullptr) {
    fl_method_channel_set_method_call_handler(self->channel, nullptr, nullptr,
                                              nullptr);
    g_clear_object(&self->channel);
  }
  StopSubprocessAndReap(self);
  CleanupTempFile(self);
  g_free(self);
}
