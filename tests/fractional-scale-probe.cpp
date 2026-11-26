/* SPDX-License-Identifier: GPL-3.0-or-later
 * Private monitor control adapted from Gnosis fractional-scale-gtk-probe.cpp,
 * https://github.com/zenos-n/gnosis/commit/ff65ebb63bd5a7e852b110292171dabafa735106
 */
#include <adwaita.h>
#include "include/capi/cef_browser_capi.h"
#include "include/capi/cef_frame_capi.h"
#include "include/capi/cef_devtools_message_observer_capi.h"
#include "include/capi/cef_registration_capi.h"
#include <atomic>
#include <json-glib/json-glib.h>
#include <unistd.h>
#include <cmath>
#include <cstring>
#include <string>
#include <string_view>
#include <cstdio>
#include <cstdlib>
#include <dlfcn.h>
static GtkWidget *content;
static cef_browser_t *browser;
static cef_browser_host_t *host;
static GDBusConnection *bus;
static bool busy;
static unsigned stage;
static gint64 started, scale_changed;
static const double scales[] = {1, 5.0 / 3, 2, 1.25, 1.5, 1};
static cef_registration_t *registration;
static cef_dev_tools_message_observer_t observer{};
static std::atomic<int> observer_refs{1};
static void fail(const char *message) { g_printerr("FRACTIONAL_SCALE_FAIL %s\n", message); _exit(77); }
static GtkWidget *find_page(GtkWidget *widget) {
  GtkWidget *last = GTK_IS_GL_AREA(widget) && gtk_widget_get_mapped(widget) ? widget : nullptr;
  for (auto *child = gtk_widget_get_first_child(widget); child; child = gtk_widget_get_next_sibling(child))
    if (auto *found = find_page(child)) last = found;
  return last;
}
static GdkTexture *largest_texture(GskRenderNode *node) {
  if (!node) return nullptr;
  auto type = gsk_render_node_get_node_type(node);
  if (type == GSK_TEXTURE_NODE) return GDK_TEXTURE(g_object_ref(gsk_texture_node_get_texture(node)));
  if (type == GSK_TEXTURE_SCALE_NODE) return GDK_TEXTURE(g_object_ref(gsk_texture_scale_node_get_texture(node)));
  GdkTexture *largest = nullptr;
  gsize count = 0;
  auto children = gsk_render_node_get_children(node, &count);
  for (gsize i = 0; i < count; ++i) {
    auto *texture = largest_texture(children[i]);
    if (!texture) continue;
    if (!largest || gdk_texture_get_width(texture) * gdk_texture_get_height(texture) >
                    gdk_texture_get_width(largest) * gdk_texture_get_height(largest)) {
      g_clear_object(&largest); largest = texture;
    } else g_object_unref(texture);
  }
  return largest;
}
static void change_scale() {
  busy = true; scale_changed = 0;
  g_dbus_connection_call(bus, "org.gnome.Mutter.DisplayConfig", "/org/gnome/Mutter/DisplayConfig",
    "org.gnome.Mutter.DisplayConfig", "GetCurrentState", nullptr, nullptr, G_DBUS_CALL_FLAGS_NONE, 5000, nullptr,
    +[](GObject *source, GAsyncResult *result, gpointer) {
      GError *error = nullptr;
      auto *state = g_dbus_connection_call_finish(G_DBUS_CONNECTION(source), result, &error);
      if (!state) fail(error->message);
      auto *serial = g_variant_get_child_value(state, 0);
      auto *monitors = g_variant_get_child_value(state, 1);
      if (g_variant_n_children(monitors) != 1) fail("expected one isolated virtual monitor");
      auto *monitor = g_variant_get_child_value(monitors, 0);
      auto *spec = g_variant_get_child_value(monitor, 0);
      auto *modes = g_variant_get_child_value(monitor, 1);
      auto *mode = g_variant_get_child_value(modes, 0);
      const char *connector, *mode_id;
      g_variant_get_child(spec, 0, "&s", &connector); g_variant_get_child(mode, 0, "&s", &mode_id);
      if (!g_str_has_prefix(connector, "Meta-")) fail("refusing to configure a physical monitor");
      GVariantBuilder physical, logical, properties;
      g_variant_builder_init(&physical, G_VARIANT_TYPE("a(ssa{sv})"));
      g_variant_builder_add(&physical, "(ss@a{sv})", connector, mode_id,
        g_variant_new_array(G_VARIANT_TYPE("{sv}"), nullptr, 0));
      g_variant_builder_init(&logical, G_VARIANT_TYPE("a(iiduba(ssa{sv}))"));
      g_variant_builder_add(&logical, "(iidub@a(ssa{sv}))", 0, 0, scales[stage], 0u, TRUE, g_variant_builder_end(&physical));
      g_variant_builder_init(&properties, G_VARIANT_TYPE("a{sv}"));
      g_variant_builder_add(&properties, "{sv}", "layout-mode", g_variant_new_uint32(1));
      g_dbus_connection_call(bus, "org.gnome.Mutter.DisplayConfig", "/org/gnome/Mutter/DisplayConfig",
        "org.gnome.Mutter.DisplayConfig", "ApplyMonitorsConfig",
        g_variant_new("(uu@a(iiduba(ssa{sv}))@a{sv})", g_variant_get_uint32(serial), 1u,
          g_variant_builder_end(&logical), g_variant_builder_end(&properties)), nullptr,
        G_DBUS_CALL_FLAGS_NONE, 5000, nullptr, +[](GObject *source, GAsyncResult *result, gpointer) {
          GError *error = nullptr;
          auto *reply = g_dbus_connection_call_finish(G_DBUS_CONNECTION(source), result, &error);
          if (!reply) fail(error->message);
          g_variant_unref(reply); busy = false;
        }, nullptr);
      g_variant_unref(mode); g_variant_unref(modes); g_variant_unref(spec);
      g_variant_unref(monitor); g_variant_unref(monitors); g_variant_unref(serial); g_variant_unref(state);
    }, nullptr);
}
static void inspect_result(const void *data, size_t size) {
    busy = false;
    if (!size) return;
    auto *parser = json_parser_new();
    if (!json_parser_load_from_data(parser, static_cast<const char *>(data), size, nullptr)) { g_object_unref(parser); return; }
    auto *root = json_node_get_object(json_parser_get_root(parser));
    auto *remote = json_object_get_object_member(root, "result");
    auto *value = remote ? json_object_get_object_member(remote, "value") : nullptr;
    if (!value) { g_object_unref(parser); return; }
    const double dpr = json_object_get_double_member(value, "dpr");
    const int width = gtk_widget_get_width(content), height = gtk_widget_get_height(content);
    auto *paintable = gtk_widget_paintable_new(content); auto *snapshot = gtk_snapshot_new();
    gdk_paintable_snapshot(paintable, GDK_SNAPSHOT(snapshot), width, height);
    auto *node = gtk_snapshot_free_to_node(snapshot); auto *texture = largest_texture(node);
    if (node) gsk_render_node_unref(node); g_object_unref(paintable);
    if (!texture) { g_object_unref(parser); return; }
    const int pixels_w = gdk_texture_get_width(texture), pixels_h = gdk_texture_get_height(texture);
    g_object_unref(texture);
    const bool match = std::abs(dpr - scales[stage]) < .001 &&
      std::abs(pixels_w - std::ceil(width * scales[stage])) <= 1 &&
      std::abs(pixels_h - std::ceil(height * scales[stage])) <= 1;
    if (!match) {
      if (g_get_monotonic_time() - scale_changed > 3000000) {
        g_printerr("FRACTIONAL_SCALE_OBSERVED expected=%.6f dpr=%.6f logical=%dx%d texture=%dx%d\n",
          scales[stage], dpr, width, height, pixels_w, pixels_h);
        fail("CEF or GLArea kept the wrong raster density");
      }
      g_object_unref(parser); return;
    }
    if (std::abs(json_object_get_double_member(value, "width") - width) > 1 ||
        std::abs(json_object_get_double_member(value, "height") - height) > 1) fail("logical viewport changed");
    const double latency = (g_get_monotonic_time() - scale_changed) / 1000.;
    g_printerr("FRACTIONAL_SCALE_STEP scale=%.6f dpr=%.6f logical=%dx%d texture=%dx%d latency=%.1fms\n",
      scales[stage], dpr, width, height, pixels_w, pixels_h, latency);
    g_object_unref(parser);
    if (stage && latency >= 400) fail("scale adoption exceeded400ms");
    if (++stage < G_N_ELEMENTS(scales)) change_scale();
    else {
      g_printerr("FRACTIONAL_SCALE_PASS CEF and actual GLArea raster at native fractional density\n");
      g_idle_add(+[](gpointer) -> gboolean {
        registration->base.release(&registration->base); registration = nullptr;
        host->base.release(&host->base); host = nullptr;
        browser->base.release(&browser->base); browser = nullptr;
        g_action_group_activate_action(G_ACTION_GROUP(g_application_get_default()), "quit", nullptr);
        return G_SOURCE_REMOVE;
      }, nullptr);
    }
}
static void method_result(cef_dev_tools_message_observer_t *, cef_browser_t *, int, int success, const void *data, size_t size) {
  if (!success || !size) { busy = false; return; }
  // Snapshotting GLArea can emit resize/render signals. Defer until CEF's
  // message-pump callback returns, just like the application's thumbnails.
  auto *reply = new std::string(static_cast<const char *>(data), size);
  g_idle_add_full(G_PRIORITY_DEFAULT_IDLE, +[](gpointer p) -> gboolean {
    auto *reply = static_cast<std::string *>(p);
    inspect_result(reply->data(), reply->size());
    return G_SOURCE_REMOVE;
  }, reply, +[](gpointer p) { delete static_cast<std::string *>(p); });
}
static gboolean tick(gpointer) {
  if (stage == G_N_ELEMENTS(scales)) return G_SOURCE_REMOVE;
  if (g_get_monotonic_time() - started > 20000000) fail("timeout");
  if (busy || browser->is_loading(browser)) return G_SOURCE_CONTINUE;
  auto *win = gtk_application_get_active_window(GTK_APPLICATION(g_application_get_default()));
  if (!win || !(content = find_page(GTK_WIDGET(win)))) return G_SOURCE_CONTINUE;
  auto *surface = gtk_native_get_surface(gtk_widget_get_native(content));
  if (std::abs(gdk_surface_get_scale(surface) - scales[stage]) > .001) return G_SOURCE_CONTINUE;
  if (!scale_changed) scale_changed = g_get_monotonic_time();
  busy = true;
  const char *request = R"CDP({"id":1,"method":"Runtime.evaluate","params":{"expression":"new Promise(resolve=>requestAnimationFrame(()=>requestAnimationFrame(()=>resolve({dpr:devicePixelRatio,width:innerWidth,height:innerHeight}))))","returnByValue":true,"awaitPromise":true}})CDP";
  if (!host->send_dev_tools_message(host, request, strlen(request))) busy = false;
  return G_SOURCE_CONTINUE;
}
static gboolean start(gpointer) {
  auto *app = g_application_get_default(); if (!app || !GTK_IS_APPLICATION(app)) return G_SOURCE_CONTINUE;
  auto *win = gtk_application_get_active_window(GTK_APPLICATION(app)); if (!win) return G_SOURCE_CONTINUE;
  content = find_page(GTK_WIDGET(win)); if (!content) return G_SOURCE_CONTINUE;
  auto get = reinterpret_cast<cef_browser_t *(*)(int)>(dlsym(RTLD_DEFAULT, "cef_browser_host_get_browser_by_identifier"));
  if (!get) fail("CEF public browser accessor unavailable");
  auto free_url = reinterpret_cast<void (*)(cef_string_userfree_t)>(dlsym(RTLD_DEFAULT, "cef_string_userfree_utf16_free"));
  if (!free_url) fail("CEF string release accessor unavailable");
  // Home has a separate browser: select the owned diagnostic page, not browser1.
  for (int id = 1; id <= 16 && !browser; ++id) {
    auto *candidate = get(id); if (!candidate) continue;
    auto *frame = candidate->get_main_frame(candidate);
    auto *url = frame ? frame->get_url(frame) : nullptr;
    const bool fixture = url && std::u16string_view(reinterpret_cast<const char16_t *>(url->str), url->length).starts_with(u"data:text/html;base64,");
    if (url) free_url(url);
    if (frame) frame->base.release(&frame->base);
    if (fixture) browser = candidate;
    else candidate->base.release(&candidate->base);
  }
  if (!browser) return G_SOURCE_CONTINUE;
  host = browser->get_host(browser);
  g_printerr("FRACTIONAL_SCALE_BROWSER id=%d\n", browser->get_identifier(browser));
  Dl_info library{}; dladdr(dlsym(RTLD_DEFAULT, "gtk_gl_area_get_type"), &library);
  g_printerr("FRACTIONAL_SCALE_GTK %s\n", library.dli_fname);
  bus = g_bus_get_sync(G_BUS_TYPE_SESSION, nullptr, nullptr); if (!bus) fail("no private bus");
  observer.base.size = sizeof(observer);
  observer.base.add_ref = +[](cef_base_ref_counted_t *) { ++observer_refs; };
  observer.base.release = +[](cef_base_ref_counted_t *) -> int { --observer_refs; return 0; };
  observer.base.has_one_ref = +[](cef_base_ref_counted_t *) -> int { return observer_refs == 1; };
  observer.base.has_at_least_one_ref = +[](cef_base_ref_counted_t *) -> int { return observer_refs >= 1; };
  observer.on_dev_tools_method_result = method_result;
  registration = host->add_dev_tools_message_observer(host, &observer);
  started = g_get_monotonic_time(); change_scale(); g_timeout_add(20, tick, nullptr);
  return G_SOURCE_REMOVE;
}
__attribute__((constructor)) static void init() {
  if (!getenv("SELECT_FRACTIONAL_TEST")) return;
  auto timeout = reinterpret_cast<guint (*)(guint, GSourceFunc, gpointer)>(dlsym(RTLD_DEFAULT, "g_timeout_add"));
  if (!timeout) return; // The Nix launcher is a separate ELF without GTK/GLib.
  char command[8192]; FILE *f = fopen("/proc/self/cmdline", "r");
  if (!f) return; const size_t n = fread(command, 1, sizeof(command), f); fclose(f);
  for (size_t i = 0; i + 7 < n; ++i) if (!memcmp(command + i, "--type=", 7)) return;
  timeout(50, start, nullptr);
}
