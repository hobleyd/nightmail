#include "clipboard_channel.h"

#include "clipboard_image.h"

namespace {

void on_image(ClipboardImage* image, gpointer data) {
  g_autoptr(FlMethodCall) call = FL_METHOD_CALL(data);
  if (image == nullptr) {
    fl_method_call_respond_success(call, nullptr, nullptr);
    return;
  }
  g_autoptr(FlValue) map = fl_value_new_map();
  gsize size = 0;
  const uint8_t* bytes =
      static_cast<const uint8_t*>(g_bytes_get_data(image->bytes, &size));
  fl_value_set_string_take(map, "bytes", fl_value_new_uint8_list(bytes, size));
  fl_value_set_string_take(map, "mimeType",
                           fl_value_new_string(image->mime_type));
  fl_value_set_string_take(map, "name", fl_value_new_string(image->name));
  fl_value_set_string_take(map, "width", fl_value_new_int(image->width));
  fl_value_set_string_take(map, "height", fl_value_new_int(image->height));
  clipboard_image_free(image);
  fl_method_call_respond_success(call, map, nullptr);
}

// The clipboard's text/html for readClipboardHtml (a copied list pastes one
// line per item). Firefox writes it as UTF-16 with a byte-order mark; Chrome
// and GTK apps as UTF-8.
void on_html(GtkClipboard*, GtkSelectionData* selection, gpointer data) {
  g_autoptr(FlMethodCall) call = FL_METHOD_CALL(data);
  gint length = 0;
  const guchar* bytes =
      selection == nullptr ? nullptr
                           : gtk_selection_data_get_data_with_length(selection,
                                                                     &length);
  g_autofree gchar* html = nullptr;
  if (bytes != nullptr && length >= 2 &&
      ((bytes[0] == 0xFF && bytes[1] == 0xFE) ||
       (bytes[0] == 0xFE && bytes[1] == 0xFF))) {
    html = g_convert(reinterpret_cast<const gchar*>(bytes), length, "UTF-8",
                     "UTF-16", nullptr, nullptr, nullptr);
  } else if (bytes != nullptr && length > 0) {
    html = g_utf8_make_valid(reinterpret_cast<const gchar*>(bytes), length);
  }
  if (html == nullptr || html[0] == '\0') {
    fl_method_call_respond_success(call, nullptr, nullptr);
    return;
  }
  g_autoptr(FlValue) value = fl_value_new_string(html);
  fl_method_call_respond_success(call, value, nullptr);
}

void method_call_cb(FlMethodChannel*, FlMethodCall* call, gpointer) {
  if (g_strcmp0(fl_method_call_get_name(call), "readHtml") == 0) {
    // Answered when GTK has the data, as readImage is; on_html drops the ref.
    gtk_clipboard_request_contents(gtk_clipboard_get(GDK_SELECTION_CLIPBOARD),
                                   gdk_atom_intern_static_string("text/html"),
                                   on_html, g_object_ref(call));
    return;
  }
  const gchar* name = fl_method_call_get_name(call);
  if (g_strcmp0(name, "writeImage") == 0 ||
      g_strcmp0(name, "writeFiles") == 0) {
    // A chat attachment's right-click Copy (writeClipboardImage /
    // writeClipboardFiles).
    FlValue* args = fl_method_call_get_args(call);
    GtkClipboard* clipboard = gtk_clipboard_get(GDK_SELECTION_CLIPBOARD);
    gboolean ok = FALSE;
    if (args != nullptr && fl_value_get_type(args) == FL_VALUE_TYPE_MAP) {
      if (g_strcmp0(name, "writeImage") == 0) {
        FlValue* bytes = fl_value_lookup_string(args, "bytes");
        if (bytes != nullptr &&
            fl_value_get_type(bytes) == FL_VALUE_TYPE_UINT8_LIST) {
          ok = clipboard_image_write(clipboard, fl_value_get_uint8_list(bytes),
                                     fl_value_get_length(bytes));
        }
      } else {
        FlValue* list = fl_value_lookup_string(args, "paths");
        if (list != nullptr && fl_value_get_type(list) == FL_VALUE_TYPE_LIST) {
          const size_t n = fl_value_get_length(list);
          g_autofree const char** paths = g_new0(const char*, n + 1);
          size_t used = 0;
          for (size_t i = 0; i < n; ++i) {
            FlValue* v = fl_value_get_list_value(list, i);
            if (fl_value_get_type(v) == FL_VALUE_TYPE_STRING) {
              paths[used++] = fl_value_get_string(v);
            }
          }
          ok = clipboard_files_write(clipboard, paths);
        }
      }
    }
    g_autoptr(FlValue) answer = fl_value_new_bool(ok);
    fl_method_call_respond_success(call, answer, nullptr);
    return;
  }
  if (g_strcmp0(name, "readImage") != 0) {
    fl_method_call_respond_not_implemented(call, nullptr);
    return;
  }
  // Answered when GTK has the clipboard's contents; on_image drops the ref.
  // A window closed meanwhile is harmless: its messenger drops the answer.
  clipboard_image_read(gtk_clipboard_get(GDK_SELECTION_CLIPBOARD), on_image,
                       g_object_ref(call));
}

}  // namespace

void clipboard_channel_register(FlPluginRegistry* registry) {
  g_autoptr(FlPluginRegistrar) registrar =
      fl_plugin_registry_get_registrar_for_plugin(registry, "ClipboardImage");
  FlBinaryMessenger* messenger = fl_plugin_registrar_get_messenger(registrar);
  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  FlMethodChannel* channel = fl_method_channel_new(
      messenger, "au.com.sharpblue.nightmail/clipboard", FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(channel, method_call_cb, nullptr,
                                            nullptr);
  // The channel lives as long as its view: dropped with it, as the relays'
  // are (window_relay.cc), so a closed window's handler goes too.
  FlView* view = fl_plugin_registrar_get_view(registrar);
  if (view != nullptr) {
    g_object_set_data_full(G_OBJECT(view), "nightmail-clipboard-channel",
                           channel, g_object_unref);
  }
}
