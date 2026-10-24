#pragma once
#include "browser.hpp"

// Each placement owns its group and page; all copies retain the same browser.
class WorkspaceTab : public CefBaseRefCounted {
public:
  explicit WorkspaceTab(CefRefPtr<Browser> source) : browser(source), name(source->name),
      closing(source->closing), loading(source->loading), is_home(source->is_home) {
    host_ = is_home ? browser->widget() : gtk_box_new(GTK_ORIENTATION_VERTICAL, 0);
    g_object_ref_sink(host_);
    if (!is_home) {
      g_object_set_data(G_OBJECT(host_), "browser", browser.get());
      g_object_set_data(G_OBJECT(host_), "workspace-tab", this);
    }
  }
  CefRefPtr<Browser> browser;
  std::string group_id;
  const std::string& name;
  const bool &closing, &loading, &is_home;
  GtkWidget* widget() const { return host_; }
  GtkWidget* surface() const { return browser->surface(); }
  GdkPaintable* thumbnail() const { return browser->thumbnail(); }
  Window* owner() const {
    auto* root = gtk_widget_get_root(host_);
    return root ? static_cast<Window*>(g_object_get_data(G_OBJECT(root), "window")) : nullptr;
  }
  void mount() {
    if (is_home || gtk_widget_get_parent(browser->widget()) == host_) return;
    if (auto* parent = gtk_widget_get_parent(browser->widget())) {
      auto* image = browser->thumbnail();
      gtk_box_remove(GTK_BOX(parent), browser->widget());
      if (image) {
        auto* preview = gtk_picture_new_for_paintable(image); g_object_unref(image);
        gtk_widget_set_hexpand(preview, true); gtk_widget_set_vexpand(preview, true);
        gtk_box_append(GTK_BOX(parent), preview);
      }
    }
    while (auto* child = gtk_widget_get_first_child(host_)) gtk_box_remove(GTK_BOX(host_), child);
    gtk_box_append(GTK_BOX(host_), browser->widget());
  }
private:
  ~WorkspaceTab() override { g_object_unref(host_); }
  GtkWidget* host_;
  IMPLEMENT_REFCOUNTING(WorkspaceTab);
};
using TabRef = CefRefPtr<WorkspaceTab>;
inline WorkspaceTab* workspace_tab(AdwTabPage* page) {
  return page ? static_cast<WorkspaceTab*>(g_object_get_data(G_OBJECT(adw_tab_page_get_child(page)), "workspace-tab")) : nullptr;
}
