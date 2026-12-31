#include "utils.h"

#include <flutter_windows.h>
#include <io.h>
#include <stdio.h>
#include <windows.h>

#include <iostream>
#include <mutex>

namespace {
std::mutex g_clean_exit_mu;
std::wstring g_clean_exit_path;
uint32_t g_clean_exit_pid = 0;

std::wstring Utf16FromUtf8(const std::string& utf8_string) {
  if (utf8_string.empty()) return std::wstring();
  int len = ::MultiByteToWideChar(CP_UTF8, 0, utf8_string.c_str(),
                                  static_cast<int>(utf8_string.size()),
                                  nullptr, 0);
  if (len <= 0) return std::wstring();
  std::wstring out(static_cast<size_t>(len), L'\0');
  if (::MultiByteToWideChar(CP_UTF8, 0, utf8_string.c_str(),
                            static_cast<int>(utf8_string.size()),
                            out.data(), len) <= 0) {
    return std::wstring();
  }
  return out;
}
}  // namespace

void CreateAndAttachConsole() {
  if (::AllocConsole()) {
    FILE *unused;
    if (freopen_s(&unused, "CONOUT$", "w", stdout)) {
      _dup2(_fileno(stdout), 1);
    }
    if (freopen_s(&unused, "CONOUT$", "w", stderr)) {
      _dup2(_fileno(stdout), 2);
    }
    std::ios::sync_with_stdio();
    FlutterDesktopResyncOutputStreams();
  }
}

std::vector<std::string> GetCommandLineArguments() {
  // Convert the UTF-16 command line arguments to UTF-8 for the Engine to use.
  int argc;
  wchar_t** argv = ::CommandLineToArgvW(::GetCommandLineW(), &argc);
  if (argv == nullptr) {
    return std::vector<std::string>();
  }

  std::vector<std::string> command_line_arguments;

  // Skip the first argument as it's the binary name.
  for (int i = 1; i < argc; i++) {
    command_line_arguments.push_back(Utf8FromUtf16(argv[i]));
  }

  ::LocalFree(argv);

  return command_line_arguments;
}

std::string Utf8FromUtf16(const wchar_t* utf16_string) {
  if (utf16_string == nullptr) {
    return std::string();
  }
  int target_length = ::WideCharToMultiByte(
      CP_UTF8, WC_ERR_INVALID_CHARS, utf16_string,
      -1, nullptr, 0, nullptr, nullptr);
  std::string utf8_string;
  if (target_length == 0 || target_length > utf8_string.max_size()) {
    return utf8_string;
  }
  utf8_string.resize(target_length);
  int converted_length = ::WideCharToMultiByte(
      CP_UTF8, WC_ERR_INVALID_CHARS, utf16_string,
      -1, utf8_string.data(),
      target_length, nullptr, nullptr);
  if (converted_length == 0) {
    return std::string();
  }
  return utf8_string;
}

void ArmCleanExitMarker(const std::string& utf8_path, uint32_t pid) {
  if (utf8_path.empty() || pid == 0 || pid != ::GetCurrentProcessId()) return;
  std::wstring wide = Utf16FromUtf8(utf8_path);
  if (wide.empty()) return;
  std::lock_guard<std::mutex> lock(g_clean_exit_mu);
  g_clean_exit_path = std::move(wide);
  g_clean_exit_pid = pid;
}

void WriteCleanExitMarkerIfArmed() {
  std::wstring path;
  uint32_t pid = 0;
  {
    std::lock_guard<std::mutex> lock(g_clean_exit_mu);
    if (g_clean_exit_path.empty() || g_clean_exit_pid == 0) return;
    path = g_clean_exit_path;
    pid = g_clean_exit_pid;
    g_clean_exit_pid = 0;
  }
  const std::wstring tmp = path + L".tmp";
  HANDLE file = ::CreateFileW(tmp.c_str(), GENERIC_WRITE, 0, nullptr,
                              CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr);
  if (file == INVALID_HANDLE_VALUE) return;
  const std::string payload = std::to_string(pid);
  DWORD written = 0;
  const BOOL ok = ::WriteFile(file, payload.data(),
                              static_cast<DWORD>(payload.size()), &written,
                              nullptr);
  ::CloseHandle(file);
  if (ok && written == payload.size()) {
    ::MoveFileExW(tmp.c_str(), path.c_str(),
                  MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH);
  } else {
    ::DeleteFileW(tmp.c_str());
  }
}
