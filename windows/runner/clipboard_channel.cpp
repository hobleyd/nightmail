#include <windows.h>  // <-- This must be the first Windows header

#include "clipboard_channel.h"

#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>

#include <cstdlib>
#include <cstring>
#include <memory>
#include <string>
#include <vector>

#include "clipboard_image.h"

namespace {

using Channel = flutter::MethodChannel<flutter::EncodableValue>;

// Kept for the app's lifetime: a MethodChannel unregisters its handler when
// destroyed. A closed window's entry is never called again — Dart is what
// calls it — so it is left in place rather than pruned.
std::vector<std::unique_ptr<Channel>> g_channels;

// The copied fragment of the clipboard's "HTML Format" (UTF-8, after a
// header whose StartFragment/EndFragment give its byte offsets), for
// readClipboardHtml: a copied list pastes one line per item. Empty when
// there is none.
std::string ReadClipboardHtml() {
  static const UINT html_format = RegisterClipboardFormatW(L"HTML Format");
  if (html_format == 0 || !IsClipboardFormatAvailable(html_format)) return {};
  bool opened = false;
  // Another process may hold it for a moment after writing.
  for (int i = 0; i < 5 && !opened; ++i) {
    opened = OpenClipboard(nullptr) != FALSE;
    if (!opened) Sleep(10);
  }
  if (!opened) return {};
  std::string data;
  if (HANDLE h = GetClipboardData(html_format)) {
    if (const char* p = static_cast<const char*>(GlobalLock(h))) {
      data.assign(p, strnlen(p, GlobalSize(h)));
      GlobalUnlock(h);
    }
  }
  CloseClipboard();
  auto offset = [&data](const char* key) -> long long {
    const size_t at = data.find(key);
    if (at == std::string::npos) return -1;
    return std::atoll(data.c_str() + at + strlen(key));
  };
  const long long start = offset("StartFragment:");
  const long long end = offset("EndFragment:");
  if (start >= 0 && end > start &&
      static_cast<size_t>(end) <= data.size()) {
    return data.substr(static_cast<size_t>(start),
                       static_cast<size_t>(end - start));
  }
  const size_t tag = data.find('<');
  return tag == std::string::npos ? std::string() : data.substr(tag);
}

}  // namespace

void RegisterClipboardChannel(flutter::BinaryMessenger* messenger) {
  auto channel = std::make_unique<Channel>(
      messenger, "au.com.sharpblue.nightmail/clipboard",
      &flutter::StandardMethodCodec::GetInstance());
  channel->SetMethodCallHandler(
      [](const flutter::MethodCall<flutter::EncodableValue>& call,
         std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
             result) {
        if (call.method_name() == "readHtml") {
          auto html = ReadClipboardHtml();
          if (html.empty()) {
            result->Success();
          } else {
            result->Success(flutter::EncodableValue(std::move(html)));
          }
          return;
        }
        if (call.method_name() != "readImage") {
          result->NotImplemented();
          return;
        }
        auto image = ReadClipboardImage();
        if (!image) {
          result->Success();
          return;
        }
        result->Success(flutter::EncodableValue(flutter::EncodableMap{
            {flutter::EncodableValue("bytes"),
             flutter::EncodableValue(std::move(image->bytes))},
            {flutter::EncodableValue("mimeType"),
             flutter::EncodableValue(image->mime_type)},
            {flutter::EncodableValue("name"),
             flutter::EncodableValue(image->name)},
            {flutter::EncodableValue("width"),
             flutter::EncodableValue(image->width)},
            {flutter::EncodableValue("height"),
             flutter::EncodableValue(image->height)},
        }));
      });
  g_channels.push_back(std::move(channel));
}
