#include "my_application.h"

#include <flutter_linux/flutter_linux.h>
#ifdef GDK_WINDOWING_X11
#include <gdk/gdkx.h>
#endif

#include "flutter/generated_plugin_registrant.h"

struct _MyApplication {
  GtkApplication parent_instance;
  char** dart_entrypoint_arguments;
};

G_DEFINE_TYPE(MyApplication, my_application, GTK_TYPE_APPLICATION)

// Hands Flutter the files dropped on the window, holding them until Flutter
// says it's ready. See lib/desktop/desktop_files.dart. A file or link opened
// with the app arrives as a command-line argument instead.
typedef struct {
  FlMethodChannel* channel;
  gboolean ready;
  gboolean dragging;
  GPtrArray* pending;
} DesktopFiles;

static DesktopFiles desktop_files = {};

static void desktop_files_flush() {
  if (!desktop_files.ready || desktop_files.pending->len == 0) {
    return;
  }
  g_autoptr(FlValue) items = fl_value_new_list();
  for (guint i = 0; i < desktop_files.pending->len; i++) {
    fl_value_append_take(
        items, fl_value_new_string(static_cast<const gchar*>(
                   g_ptr_array_index(desktop_files.pending, i))));
  }
  g_ptr_array_set_size(desktop_files.pending, 0);
  fl_method_channel_invoke_method(desktop_files.channel, "open", items,
                                  nullptr, nullptr, nullptr);
}

static void desktop_files_say(const gchar* method) {
  if (desktop_files.ready) {
    fl_method_channel_invoke_method(desktop_files.channel, method, nullptr,
                                    nullptr, nullptr, nullptr);
  }
}

static void desktop_files_method_call(FlMethodChannel* channel,
                                      FlMethodCall* call, gpointer user_data) {
  if (g_strcmp0(fl_method_call_get_name(call), "ready") != 0) {
    fl_method_call_respond_not_implemented(call, nullptr);
    return;
  }
  desktop_files.ready = TRUE;
  desktop_files_flush();
  fl_method_call_respond_success(call, nullptr, nullptr);
}

static gboolean desktop_files_drag_motion(GtkWidget* widget,
                                          GdkDragContext* context, gint x,
                                          gint y, guint time,
                                          gpointer user_data) {
  // Only a drag of files gets the hint, not one of text.
  const gboolean files =
      gtk_drag_dest_find_target(widget, context, nullptr) != GDK_NONE;
  if (files && !desktop_files.dragging) {
    desktop_files.dragging = TRUE;
    desktop_files_say("dragEntered");
  }
  return FALSE;
}

static void desktop_files_drag_leave(GtkWidget* widget,
                                     GdkDragContext* context, guint time,
                                     gpointer user_data) {
  if (desktop_files.dragging) {
    desktop_files.dragging = FALSE;
    desktop_files_say("dragExited");
  }
}

static void desktop_files_drag_data_received(GtkWidget* widget,
                                             GdkDragContext* context, gint x,
                                             gint y, GtkSelectionData* data,
                                             guint info, guint time,
                                             gpointer user_data) {
  // The drop ends the drag, so the hint goes.
  desktop_files_drag_leave(widget, context, time, user_data);
  g_auto(GStrv) uris = gtk_selection_data_get_uris(data);
  for (gchar** uri = uris; uri != nullptr && *uri != nullptr; uri++) {
    g_autofree gchar* host = nullptr;
    gchar* path = g_filename_from_uri(*uri, &host, nullptr);
    // A file on another host has a path here that names a different file.
    if (path != nullptr && host != nullptr && g_strcmp0(host, "localhost") != 0) {
      g_clear_pointer(&path, g_free);
    }
    if (path != nullptr) {
      g_ptr_array_add(desktop_files.pending, path);
    }
  }
  desktop_files_flush();
}

// The Flutter view takes no drags, so a file dropped anywhere on it comes to
// the window.
static void desktop_files_attach(GtkWindow* window, FlView* view) {
  desktop_files.pending = g_ptr_array_new_with_free_func(g_free);
  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  desktop_files.channel = fl_method_channel_new(
      fl_engine_get_binary_messenger(fl_view_get_engine(view)),
      "frostsnap/desktop_files", FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(
      desktop_files.channel, desktop_files_method_call, nullptr, nullptr);

  // GTK_DEST_DEFAULT_ALL answers the drag and finishes the drop. These only
  // tell Flutter.
  g_signal_connect(window, "drag-motion",
                   G_CALLBACK(desktop_files_drag_motion), nullptr);
  g_signal_connect(window, "drag-leave", G_CALLBACK(desktop_files_drag_leave),
                   nullptr);
  g_signal_connect(window, "drag-data-received",
                   G_CALLBACK(desktop_files_drag_data_received), nullptr);
  static const GtkTargetEntry uri_list = {const_cast<gchar*>("text/uri-list"),
                                          0, 0};
  gtk_drag_dest_set(GTK_WIDGET(window), GTK_DEST_DEFAULT_ALL, &uri_list, 1,
                    GDK_ACTION_COPY);
}

// Implements GApplication::activate.
static void my_application_activate(GApplication* application) {
  MyApplication* self = MY_APPLICATION(application);
  GtkWindow* window =
      GTK_WINDOW(gtk_application_window_new(GTK_APPLICATION(application)));

  // Use a header bar when running in GNOME as this is the common style used
  // by applications and is the setup most users will be using (e.g. Ubuntu
  // desktop).
  // If running on X and not using GNOME then just use a traditional title bar
  // in case the window manager does more exotic layout, e.g. tiling.
  // If running on Wayland assume the header bar will work (may need changing
  // if future cases occur).
  gboolean use_header_bar = TRUE;
#ifdef GDK_WINDOWING_X11
  GdkScreen* screen = gtk_window_get_screen(window);
  if (GDK_IS_X11_SCREEN(screen)) {
    const gchar* wm_name = gdk_x11_screen_get_window_manager_name(screen);
    if (g_strcmp0(wm_name, "GNOME Shell") != 0) {
      use_header_bar = FALSE;
    }
  }
#endif
  if (use_header_bar) {
    GtkHeaderBar* header_bar = GTK_HEADER_BAR(gtk_header_bar_new());
    gtk_widget_show(GTK_WIDGET(header_bar));
    gtk_header_bar_set_title(header_bar, "Frostsnap");
    gtk_header_bar_set_show_close_button(header_bar, TRUE);
    gtk_window_set_titlebar(window, GTK_WIDGET(header_bar));
  } else {
    gtk_window_set_title(window, "Frostsnap");
  }

  // Keep in step with desktopDefaultWindowSize and desktopMinWindowSize in
  // lib/desktop/desktop_layout.dart: below the minimum, parts of the desktop
  // layout would be cut off.
  gtk_window_set_default_size(window, 1280, 800);
  gtk_widget_show(GTK_WIDGET(window));

  g_autoptr(FlDartProject) project = fl_dart_project_new();
  fl_dart_project_set_dart_entrypoint_arguments(project, self->dart_entrypoint_arguments);

  FlView* view = fl_view_new(project);
  // A minimum on the view, not the window, so it is exact whether or not a
  // header bar shares the window.
  gtk_widget_set_size_request(GTK_WIDGET(view), 1140, 600);
  gtk_widget_show(GTK_WIDGET(view));
  gtk_container_add(GTK_CONTAINER(window), GTK_WIDGET(view));

  fl_register_plugins(FL_PLUGIN_REGISTRY(view));
  desktop_files_attach(window, view);

  gtk_widget_grab_focus(GTK_WIDGET(view));
}

// Implements GApplication::local_command_line.
static gboolean my_application_local_command_line(GApplication* application, gchar*** arguments, int* exit_status) {
  MyApplication* self = MY_APPLICATION(application);
  // Strip out the first argument as it is the binary name.
  self->dart_entrypoint_arguments = g_strdupv(*arguments + 1);

  g_autoptr(GError) error = nullptr;
  if (!g_application_register(application, nullptr, &error)) {
     g_warning("Failed to register: %s", error->message);
     *exit_status = 1;
     return TRUE;
  }

  g_application_activate(application);
  *exit_status = 0;

  return TRUE;
}

// Implements GApplication::startup.
static void my_application_startup(GApplication* application) {
  //MyApplication* self = MY_APPLICATION(object);

  // Perform any actions required at application startup.

  G_APPLICATION_CLASS(my_application_parent_class)->startup(application);
}

// Implements GApplication::shutdown.
static void my_application_shutdown(GApplication* application) {
  //MyApplication* self = MY_APPLICATION(object);

  // Perform any actions required at application shutdown.

  G_APPLICATION_CLASS(my_application_parent_class)->shutdown(application);
}

// Implements GObject::dispose.
static void my_application_dispose(GObject* object) {
  MyApplication* self = MY_APPLICATION(object);
  g_clear_pointer(&self->dart_entrypoint_arguments, g_strfreev);
  G_OBJECT_CLASS(my_application_parent_class)->dispose(object);
}

static void my_application_class_init(MyApplicationClass* klass) {
  G_APPLICATION_CLASS(klass)->activate = my_application_activate;
  G_APPLICATION_CLASS(klass)->local_command_line = my_application_local_command_line;
  G_APPLICATION_CLASS(klass)->startup = my_application_startup;
  G_APPLICATION_CLASS(klass)->shutdown = my_application_shutdown;
  G_OBJECT_CLASS(klass)->dispose = my_application_dispose;
}

static void my_application_init(MyApplication* self) {}

MyApplication* my_application_new() {
  // Set the program name to the application ID, which helps various systems
  // like GTK and desktop environments map this running application to its
  // corresponding .desktop file. This ensures better integration by allowing
  // the application to be recognized beyond its binary name.
  g_set_prgname(APPLICATION_ID);

  return MY_APPLICATION(g_object_new(my_application_get_type(),
                                     "application-id", APPLICATION_ID,
                                     "flags", G_APPLICATION_NON_UNIQUE,
                                     nullptr));
}
