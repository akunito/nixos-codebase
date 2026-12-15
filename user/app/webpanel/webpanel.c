// webpanel: one WebKitGTK view, no chrome. State in $XDG_CONFIG_HOME/webpanel/{url,opacity,zoom}.
// Opacity is the sway `opacity` of our own window (compositor-side, works on any page); this app owns it,
// no sway rule sets it, so there is one source of truth.
// The remembered URL is the one typed/passed (Ctrl+L, --url), not the last page clicked to: restart = home page.
// The capture-phase key controller shadows these keys for the page: Ctrl+L/R/0/=/-/+, F5, Alt+Left/Right,
// Ctrl+Shift+Up/Down/0 (Google Docs / web editors lose those inside the panel).
// Single instance: `webpanel --url U | --opacity [+-]V | --zoom [+-]V | --show-url | --bg up|down|auto` is forwarded
// to the running one. Given alone (or together), --status and --bg never start the panel (the mouse pad fires --bg
// blindly); combined with any other option they do.
#include <gtk/gtk.h>
#include <webkit/webkit.h>
#include <json-glib/json-glib.h>
#include <stdlib.h>
#include <unistd.h>
#include <signal.h>
#include <sys/prctl.h>
#include <string.h>

#define APP_ID "com.akunito.webpanel"
#define DEFAULT_OPACITY 0.80
#define OPACITY_MIN 0.10
#define OPACITY_STEP 0.05
#define BG_STEP 0.10
#define ZOOM_STEP 0.10

static GtkWidget *g_win, *g_view, *g_entry, *g_bar;
static char *g_cfg_dir;
static double g_opacity = DEFAULT_OPACITY, g_zoom = 1.0;
static guint g_opacity_tries, g_save_src;
static gboolean g_placed; // geometry restored on this map; nothing is saved before, or the default spot would win
static char g_crit[128];  // [app_id pid] criteria of our own window

static char *cfg_path(const char *name) { return g_build_filename(g_cfg_dir, name, NULL); }

static char *cfg_read(const char *name) {
  char *p = cfg_path(name), *s = NULL;
  if (g_file_get_contents(p, &s, NULL, NULL)) g_strstrip(s);
  g_free(p);
  if (s && !*s) { g_free(s); s = NULL; }
  return s;
}

static void cfg_write(const char *name, const char *val) {
  char *p = cfg_path(name);
  g_file_set_contents(p, val, -1, NULL);
  g_free(p);
}

static void cfg_write_double(const char *name, double v) {
  char buf[G_ASCII_DTOSTR_BUF_SIZE];
  cfg_write(name, g_ascii_formatd(buf, sizeof buf, "%.2f", v));
}

static double cfg_read_double(const char *name, double def) {
  char *s = cfg_read(name);
  double v = s ? g_ascii_strtod(s, NULL) : def;
  g_free(s);
  return v > 0 ? v : def;
}

// swaymsg exits non-zero while the window is not yet in the tree ("No matching node"), so the first
// apply after startup retries from a timeout instead of racing the map.
static gboolean sway_cmd(const char *cmd) {
  char *full = g_strconcat(g_crit, " ", cmd, NULL);
  char *argv[] = {"swaymsg", "-q", full, NULL};
  int status = -1;
  gboolean ok = g_spawn_sync(NULL, argv, NULL, G_SPAWN_SEARCH_PATH | G_SPAWN_STDOUT_TO_DEV_NULL | G_SPAWN_STDERR_TO_DEV_NULL,
                             NULL, NULL, NULL, NULL, &status, NULL) && g_spawn_check_wait_status(status, NULL);
  g_free(full);
  return ok;
}

static gboolean sway_opacity(void) {
  char cmd[64], val[G_ASCII_DTOSTR_BUF_SIZE];
  g_snprintf(cmd, sizeof cmd, "opacity %s", g_ascii_formatd(val, sizeof val, "%.2f", g_opacity));
  return sway_cmd(cmd);
}

// ---- geometry: $cfg/geometry = "<make>|<model>|<serial>\t<x> <y> <w> <h>", x/y relative to that output.
// Kept by the app because the sway-apps placement journal skips windows that are born floating, sticky or pinned.
static JsonParser *sway_tree(void) {
  char *argv[] = {"swaymsg", "-r", "-t", "get_tree", NULL}, *out = NULL;
  int status = -1;
  JsonParser *p = NULL;
  if (g_spawn_sync(NULL, argv, NULL, G_SPAWN_SEARCH_PATH | G_SPAWN_STDERR_TO_DEV_NULL, NULL, NULL, &out, NULL, &status, NULL) &&
      g_spawn_check_wait_status(status, NULL)) {
    p = json_parser_new();
    if (!json_parser_load_from_data(p, out, -1, NULL)) g_clear_object(&p);
  }
  g_free(out);
  return p;
}

static char *output_ident(JsonObject *o) {
  char *id = g_strdup_printf("%s|%s|%s", json_object_get_string_member_with_default(o, "make", ""),
                             json_object_get_string_member_with_default(o, "model", ""),
                             json_object_get_string_member_with_default(o, "serial", ""));
  return g_strstrip(id);
}

static void rect_of(JsonObject *n, int r[4]) {
  JsonObject *o = json_object_get_object_member(n, "rect");
  r[0] = json_object_get_int_member(o, "x"); r[1] = json_object_get_int_member(o, "y");
  r[2] = json_object_get_int_member(o, "width"); r[3] = json_object_get_int_member(o, "height");
}

static JsonObject *find_pid(JsonObject *n, gint64 pid) {
  if (json_object_has_member(n, "pid") && json_object_get_int_member(n, "pid") == pid) return n;
  static const char *const kids[] = {"nodes", "floating_nodes"};
  for (int k = 0; k < 2; k++) {
    JsonArray *a = json_object_has_member(n, kids[k]) ? json_object_get_array_member(n, kids[k]) : NULL;
    for (guint i = 0; a && i < json_array_get_length(a); i++) {
      JsonObject *f = find_pid(json_array_get_object_element(a, i), pid);
      if (f) return f;
    }
  }
  return NULL;
}

static JsonArray *outputs_of(JsonParser *p) {
  return json_object_get_array_member(json_node_get_object(json_parser_get_root(p)), "nodes");
}

// Our view and the output node it hangs under (scratchpad = output "__i3").
static JsonObject *find_mine(JsonParser *p, JsonObject **out) {
  JsonArray *outs = outputs_of(p);
  for (guint i = 0; i < json_array_get_length(outs); i++) {
    JsonObject *o = json_array_get_object_element(outs, i), *w = find_pid(o, getpid());
    if (w) { *out = o; return w; }
  }
  return NULL;
}

static gboolean is_scratch(JsonObject *o) {
  return !g_strcmp0(json_object_get_string_member_with_default(o, "name", ""), "__i3");
}

static int g_target[4];
static guint g_verify_n;
static const guint VERIFY_MS[] = {150, 500, 1500};

static char *place_cmd(void) {
  return g_strdup_printf("resize set %d px %d px, move absolute position %d px %d px",
                         g_target[2], g_target[3], g_target[0], g_target[1]);
}

// A GTK commit after our resize resizes the floating con back to the commit and emits no window event
// (sway xdg_shell handle_commit; placement_run.py measured 6/6 snap-backs for a GTK4 window, some > 400 ms
// late), so look again a few times and resend.
static gboolean verify_place(gpointer d) {
  (void)d;
  JsonParser *p = sway_tree();
  if (p) {
    JsonObject *o = NULL, *w = find_mine(p, &o);
    int r[4];
    if (w && !is_scratch(o) && !g_strcmp0(json_object_get_string_member_with_default(w, "type", ""), "floating_con")) {
      rect_of(w, r);
      // Right size, other position = the person moved it already (a drag right after showing it): stop.
      if (r[2] == g_target[2] && r[3] == g_target[3] && (r[0] != g_target[0] || r[1] != g_target[1])) {
        g_object_unref(p);
        return G_SOURCE_REMOVE;
      }
      if (memcmp(r, g_target, sizeof r)) { char *c = place_cmd(); sway_cmd(c); g_free(c); }
    }
    g_object_unref(p);
  }
  if (++g_verify_n < G_N_ELEMENTS(VERIFY_MS)) g_timeout_add(VERIFY_MS[g_verify_n] - VERIFY_MS[g_verify_n - 1], verify_place, NULL);
  return G_SOURCE_REMOVE;
}

// Saved output if connected (saved rect), else the first output whose make/model/connector contains
// WEBPANEL_DEFAULT_OUTPUT (centred, saved size if any). Everything absolute and without `move to output`:
// plain `move position` is relative to the workspace's usable area (measured 2026-11-10 on DESK: "move position
// 100 200" landed at 104,238 -> drift on every launch), `move to output` fails for a sticky con already on that
// output and refocuses the old workspace when it succeeds; `move absolute position` crosses outputs by itself.
static void place(JsonParser *p) {
  JsonObject *mo = NULL, *mw = find_mine(p, &mo);
  if (!mw) return;
  char *saved = cfg_read("geometry"), *tab = saved ? strchr(saved, '\t') : NULL;
  int g[4] = {0}, have = tab && sscanf(tab + 1, "%d %d %d %d", &g[0], &g[1], &g[2], &g[3]) == 4 && g[2] > 0 && g[3] > 0;
  if (tab) *tab = 0;
  const char *want = g_getenv("WEBPANEL_DEFAULT_OUTPUT");
  char *lwant = want && *want ? g_ascii_strdown(want, -1) : NULL;
  int sr[4], dr[4], found_saved = 0, found_default = 0;
  JsonArray *outs = outputs_of(p);
  for (guint i = 0; i < json_array_get_length(outs); i++) {
    JsonObject *o = json_array_get_object_element(outs, i);
    if (is_scratch(o)) continue;
    char *id = output_ident(o);
    if (have && !found_saved && !strcmp(id, saved)) { rect_of(o, sr); found_saved = 1; }
    if (lwant && !found_default) {
      char *hay = g_ascii_strdown(id, -1);
      if (strstr(hay, lwant) || !g_ascii_strcasecmp(json_object_get_string_member_with_default(o, "name", ""), want)) {
        rect_of(o, dr); found_default = 1;
      }
      g_free(hay);
    }
    g_free(id);
  }
  g_free(lwant); g_free(saved);
  int *orc, t[4];
  if (found_saved) { orc = sr; t[0] = sr[0] + g[0]; t[1] = sr[1] + g[1]; t[2] = g[2]; t[3] = g[3]; }
  else if (found_default) {
    int cur[4];
    rect_of(mw, cur);
    orc = dr; t[2] = have ? g[2] : cur[2]; t[3] = have ? g[3] : cur[3];
    t[0] = dr[0] + (dr[2] - t[2]) / 2; t[1] = dr[1] + (dr[3] - t[3]) / 2;
  } else return;
  // After an output mode/scale change the saved rect may not fit: keep it fully on that output.
  t[2] = MIN(t[2], orc[2]); t[3] = MIN(t[3], orc[3]);
  t[0] = CLAMP(t[0], orc[0], orc[0] + orc[2] - t[2]); t[1] = CLAMP(t[1], orc[1], orc[1] + orc[3] - t[3]);
  memcpy(g_target, t, sizeof t);
  char *c = place_cmd();
  sway_cmd(c);
  g_free(c);
  g_verify_n = 0;
  g_timeout_add(VERIFY_MS[0], verify_place, NULL);
}

// Scratchpad show lands on whichever output has focus (sway root_scratchpad_show) and emits window:move like a
// drag; recording that would re-home the panel without the person moving it. So hidden -> shown re-places from
// the file instead of saving.
static gboolean g_hidden;

static void save_geometry(void) {
  if (!g_placed) return;
  JsonParser *p = sway_tree();
  if (!p) return;
  JsonObject *o = NULL, *w = find_mine(p, &o);
  if (!w) { g_object_unref(p); return; }
  if (is_scratch(o)) { g_hidden = TRUE; g_object_unref(p); return; }
  if (g_hidden) { g_hidden = FALSE; place(p); g_object_unref(p); return; }
  // Only the floating container itself carries the rect worth keeping; a tiled window has no free geometry.
  if (!g_strcmp0(json_object_get_string_member_with_default(w, "type", ""), "floating_con")) {
    int orc[4], wr[4];
    rect_of(o, orc); rect_of(w, wr);
    char *id = output_ident(o);
    char *line = g_strdup_printf("%s\t%d %d %d %d", id, wr[0] - orc[0], wr[1] - orc[1], wr[2], wr[3]);
    char *old = cfg_read("geometry");
    if (g_strcmp0(old, line)) cfg_write("geometry", line);
    g_free(old); g_free(line); g_free(id);
  }
  g_object_unref(p);
}

static gboolean save_due(gpointer d) {
  (void)d;
  g_save_src = 0;
  save_geometry();
  return G_SOURCE_REMOVE;
}

static char g_pidkey[32]; // "pid": N,  -- json-c spaced format, one event per line (measured)

// sway window events (incl. the stacking patch's window:move on floating drag/resize) for our pid -> debounced save.
static void on_event_line(GObject *src, GAsyncResult *res, gpointer d) {
  GDataInputStream *in = G_DATA_INPUT_STREAM(src);
  gsize len;
  char *line = g_data_input_stream_read_line_finish(in, res, &len, NULL);
  if (!line) { g_object_unref(in); return; } // swaymsg gone (sway restart): stop listening, close-request still saves
  if (g_placed && strstr(line, g_pidkey)) { // cheap prefilter; the tree read in save_geometry does the real match
    if (g_save_src) g_source_remove(g_save_src);
    g_save_src = g_timeout_add(g_hidden ? 30 : 400, save_due, NULL); // shown again: re-place before it is seen elsewhere
  }
  g_free(line);
  g_data_input_stream_read_line_async(in, G_PRIORITY_LOW, NULL, on_event_line, d);
}

// swaymsg -m blocks in recv and would only notice our exit at its next write (next window event anywhere).
static void child_setup(gpointer d) {
  (void)d;
  prctl(PR_SET_PDEATHSIG, SIGTERM);
}

static void watch_events(void) {
  GSubprocessLauncher *l = g_subprocess_launcher_new(G_SUBPROCESS_FLAGS_STDOUT_PIPE | G_SUBPROCESS_FLAGS_STDERR_SILENCE);
  g_subprocess_launcher_set_child_setup(l, child_setup, NULL, NULL);
  GSubprocess *sp = g_subprocess_launcher_spawn(l, NULL, "swaymsg", "-r", "-m", "-t", "subscribe", "[\"window\"]", NULL);
  g_object_unref(l);
  if (!sp) return;
  GDataInputStream *in = g_data_input_stream_new(g_subprocess_get_stdout_pipe(sp));
  g_object_unref(sp); // GSubprocess stays alive through its own child watch and reaps the child
  g_data_input_stream_read_line_async(in, G_PRIORITY_LOW, NULL, on_event_line, NULL);
}

// First successful command = window is in the tree: then place it once and start remembering.
static gboolean on_present(void) {
  if (!sway_opacity()) return FALSE;
  if (!g_placed) {
    JsonParser *p = sway_tree();
    if (p) { place(p); g_object_unref(p); }
    g_placed = TRUE;
  }
  return TRUE;
}

// Fast phase 40 x 50 ms from GtkWidget::map, then a slow phase 500 ms up to 60 s (cold start after a rebuild
// or under gaming load can map later than 2 s; a hard stop left the window at 100 % silently).
static gboolean opacity_retry_slow(gpointer d) {
  (void)d;
  if (on_present() || ++g_opacity_tries >= 160) return G_SOURCE_REMOVE;
  return G_SOURCE_CONTINUE;
}

static gboolean opacity_retry(gpointer d) {
  (void)d;
  if (on_present()) return G_SOURCE_REMOVE;
  if (++g_opacity_tries >= 40) { g_timeout_add(500, opacity_retry_slow, NULL); return G_SOURCE_REMOVE; }
  return G_SOURCE_CONTINUE;
}

// GTK's "mapped" is TRUE as soon as gtk_window_present runs, before any buffer reaches sway: the transparency gotcha
// needs a painted frame, so a pad level is only painted once after-paint has fired (audit 2026-12-09).
static gboolean g_framed;
static double g_bg;
static gboolean g_meta_clear;
static void bg_paint(gboolean clear);
static void on_first_paint(GdkFrameClock *fc, gpointer d) {
  (void)d;
  g_framed = TRUE;
  g_signal_handlers_disconnect_by_func(fc, on_first_paint, NULL);
  if (g_bg >= 0) bg_paint(g_meta_clear);
}

static void on_map(GtkWidget *w, gpointer d) {
  (void)w; (void)d;
  g_opacity_tries = 0;
  if (!g_framed) g_signal_connect(gtk_widget_get_frame_clock(w), "after-paint", G_CALLBACK(on_first_paint), NULL);
  if (!on_present()) g_timeout_add(50, opacity_retry, NULL);
}

static void on_pointer_enter(GtkEventControllerMotion *c, double x, double y, gpointer d) {
  (void)c; (void)x; (void)y; (void)d;
  gtk_widget_add_css_class(g_win, "hover");
}

static void on_pointer_leave(GtkEventControllerMotion *c, gpointer d) {
  (void)c; (void)d;
  gtk_widget_remove_css_class(g_win, "hover");
}

static gboolean on_close_request(GtkWindow *w, gpointer d) {
  (void)w; (void)d;
  save_geometry();
  return FALSE;
}

static void set_opacity(double v) {
  g_opacity = CLAMP(v, OPACITY_MIN, 1.0);
  cfg_write_double("opacity", g_opacity);
  sway_opacity();
}

// Background level (mouse pad, Diego 2026-12-09): the pad fades the BACKGROUND, never the text — window opacity
// (Ctrl+Shift+Up/Down) fades both. g_bg < 0 = auto: the page decides (white "light", or nothing with the
// webpanel-transparent meta). 0..1 = white window background at that alpha AND the page's own html/body background
// stripped by a user stylesheet (user !important beats the page's), so 0 leaves only the text and the elements.
static double g_bg = -1;
static gboolean g_meta_clear;          // last meta check: the page asked for no background
static GtkCssProvider *g_bgcss;
static WebKitUserStyleSheet *g_nobg;
static gboolean g_nobg_on;

// Only for a window past its first frame (mapping gotcha above on_transparent_meta).
static void bg_paint(gboolean clear) {
  if (g_bg >= 0) {
    gtk_widget_remove_css_class(g_win, "light"); gtk_widget_remove_css_class(g_win, "background");
    gtk_widget_add_css_class(g_win, "padbg");
    return;
  }
  gtk_widget_remove_css_class(g_win, "padbg");
  if (clear) { gtk_widget_remove_css_class(g_win, "light"); gtk_widget_remove_css_class(g_win, "background"); }
  else { gtk_widget_add_css_class(g_win, "light"); gtk_widget_add_css_class(g_win, "background"); }
}

static void bg_css(void) {
  char a[G_ASCII_DTOSTR_BUF_SIZE], css[96];
  g_snprintf(css, sizeof css, "window.webpanel.padbg{background:rgba(255,255,255,%s);}",
             g_ascii_formatd(a, sizeof a, "%.2f", MAX(g_bg, 0.0)));
  gtk_css_provider_load_from_string(g_bgcss, css);
  WebKitUserContentManager *m = webkit_web_view_get_user_content_manager(WEBKIT_WEB_VIEW(g_view));
  if ((g_bg >= 0) != g_nobg_on) {
    g_nobg_on = g_bg >= 0;
    if (g_nobg_on) webkit_user_content_manager_add_style_sheet(m, g_nobg);
    else webkit_user_content_manager_remove_style_sheet(m, g_nobg);
  }
}

static void bg_set(double v) {
  g_bg = v < 0 ? -1 : CLAMP(v, 0.0, 1.0);
  if (g_bg < 0) cfg_write("background", "auto"); else cfg_write_double("background", g_bg);
  bg_css();
  if (g_framed) bg_paint(g_meta_clear); // else the load path paints it after the first frame
}

// Steps snap to the 0.10 grid (0.45 -> 0.50 up, 0.40 down); from auto they start at what shows (0 or 1).
static void bg_step(gboolean up) {
  double cur = g_bg >= 0 ? g_bg : (g_meta_clear ? 0.0 : 1.0), t = cur * 10.0;
  if (up) {
    if (cur < 1.0 - 1e-6) bg_set(MIN(1.0, (int)(t + 1e-6) / 10.0 + BG_STEP));
    else if (g_bg < 0) bg_set(1.0);
    return;
  }
  if (cur <= 1e-6) { if (g_bg < 0) bg_set(0.0); return; }
  int c = (int)(t - 1e-6); if (c < t - 1e-6) c++; // ceil without libm
  bg_set(MAX(0.0, c / 10.0 - BG_STEP));
}

static void set_zoom(double v) {
  g_zoom = CLAMP(v, 0.3, 3.0);
  webkit_web_view_set_zoom_level(WEBKIT_WEB_VIEW(g_view), g_zoom);
  cfg_write_double("zoom", g_zoom);
}

// Has a scheme -> as is. LAN-ish host (localhost, dotless name, RFC1918 / loopback literal) -> http, else https.
static char *normalize_url(const char *raw) {
  char *in = g_strstrip(g_strdup(raw)), *out;
  const char *sc = g_uri_peek_scheme(in); // interned by GLib, never freed
  // "host:port" parses as scheme "host"; a real scheme is followed by "//" or is a known non-hierarchical one.
  gboolean has_scheme = sc && (strstr(in, "://") || !strcmp(sc, "about") || !strcmp(sc, "data") || !strcmp(sc, "file"));
  if (has_scheme) return in;
  size_t hl = strcspn(in, ":/?#");
  char *host = g_strndup(in, hl);
  gboolean lan = !strcmp(host, "localhost") || !strchr(host, '.') || g_str_has_prefix(host, "127.") ||
                 g_str_has_prefix(host, "10.") || g_str_has_prefix(host, "192.168.") ||
                 (g_str_has_prefix(host, "172.") && atoi(host + 4) >= 16 && atoi(host + 4) <= 31) ||
                 g_str_has_suffix(host, ".local") || g_str_has_suffix(host, ".lan");
  out = g_strconcat(lan ? "http://" : "https://", in, NULL);
  g_free(host); g_free(in);
  return out;
}

static void load_url(const char *in) {
  if (!*in) return;
  char *u = normalize_url(in);
  cfg_write("url", u);
  webkit_web_view_load_uri(WEBKIT_WEB_VIEW(g_view), u);
  g_free(u);
}

static void bar_show(gboolean on) {
  if (on) {
    const char *cur = webkit_web_view_get_uri(WEBKIT_WEB_VIEW(g_view));
    gtk_editable_set_text(GTK_EDITABLE(g_entry), cur ? cur : "");
    gtk_widget_set_visible(g_bar, TRUE);
    gtk_widget_grab_focus(g_entry);
    gtk_editable_select_region(GTK_EDITABLE(g_entry), 0, -1);
  } else {
    gtk_widget_set_visible(g_bar, FALSE);
    gtk_widget_grab_focus(g_view);
  }
}

static void on_entry_activate(GtkEntry *e, gpointer d) {
  (void)d;
  const char *t = gtk_editable_get_text(GTK_EDITABLE(e));
  load_url(t);
  bar_show(FALSE);
}

static gboolean on_key(GtkEventControllerKey *c, guint kv, guint kc, GdkModifierType st, gpointer d) {
  (void)c; (void)kc; (void)d;
  st &= GDK_CONTROL_MASK | GDK_SHIFT_MASK | GDK_ALT_MASK;
  kv = gdk_keyval_to_lower(kv); // CapsLock delivers GDK_KEY_L

  WebKitWebView *v = WEBKIT_WEB_VIEW(g_view);
  if (kv == GDK_KEY_Escape && gtk_widget_get_visible(g_bar)) { bar_show(FALSE); return TRUE; }
  if (st == GDK_CONTROL_MASK) {
    switch (kv) {
      case GDK_KEY_l: bar_show(TRUE); return TRUE;
      case GDK_KEY_r: webkit_web_view_reload(v); return TRUE;
      case GDK_KEY_equal: case GDK_KEY_plus: case GDK_KEY_KP_Add: set_zoom(g_zoom + ZOOM_STEP); return TRUE;
      case GDK_KEY_minus: case GDK_KEY_KP_Subtract: set_zoom(g_zoom - ZOOM_STEP); return TRUE;
      case GDK_KEY_0: set_zoom(1.0); return TRUE;
    }
  } else if (st == (GDK_CONTROL_MASK | GDK_SHIFT_MASK)) {
    switch (kv) {
      case GDK_KEY_Up: set_opacity(g_opacity + OPACITY_STEP); return TRUE;
      case GDK_KEY_Down: set_opacity(g_opacity - OPACITY_STEP); return TRUE;
      case GDK_KEY_parenright: case GDK_KEY_0: set_opacity(DEFAULT_OPACITY); bg_set(-1); return TRUE;
      // us/pl: "+" is Shift+= and arrives with SHIFT set (GTK does not strip consumed modifiers here).
      case GDK_KEY_plus: set_zoom(g_zoom + ZOOM_STEP); return TRUE;
    }
  } else if (st == GDK_ALT_MASK) {
    if (kv == GDK_KEY_Left) { webkit_web_view_go_back(v); return TRUE; }
    if (kv == GDK_KEY_Right) { webkit_web_view_go_forward(v); return TRUE; }
  } else if (st == 0 && kv == GDK_KEY_F5) { webkit_web_view_reload(v); return TRUE; }
  return FALSE;
}

// Background after the first commit (Diego 2026-11-12): the view itself is transparent and the GTK window paints the
// page background, white by default ("light" class, what unstyled pages had before) or nothing when the page carries
// <meta name="webpanel-transparent"> (e.g. a compact overlay view: the desktop shows through). Measured on DESK
// (GTK 4.22.5, WebKitGTK 2.54.1, radv): switching the view from opaque to alpha 0 mid-life renders correctly, but a
// toplevel whose background is transparent BEFORE its first frame never maps on Wayland (no wl_surface.attach with
// the Vulkan, GL and cairo renderers alike), so transparency is only ever applied to a window that already shows.
// A reply belongs to the FINISHED that asked for it (gen): a failed load emits FINISHED right after load-failed, so its
// check runs on the previous document and may answer after the error page's own check (audit 2026-12-08: a late
// "false" would paint the window white over the translucent error page).
static unsigned g_meta_gen;
static guint g_retry;      // pending error-page retry (one at a time)
static char *g_retry_uri;
static gboolean g_err_page; // the next COMMITTED is the error page's (set before load_alternate_html)
static void on_transparent_meta(GObject *src, GAsyncResult *res, gpointer d) {
  GError *e = NULL;
  JSCValue *v = webkit_web_view_evaluate_javascript_finish(WEBKIT_WEB_VIEW(src), res, &e);
  gboolean clear = v && jsc_value_is_boolean(v) && jsc_value_to_boolean(v);
  if (v) g_object_unref(v);
  if (e) g_error_free(e);
  if (!g_win || GPOINTER_TO_UINT(d) != g_meta_gen) return;
  g_meta_clear = clear;
  if (g_bg < 0 || g_framed) bg_paint(clear); // auto keeps its old timing; a pad level waits for on_first_paint
}

static void on_load_changed(WebKitWebView *v, WebKitLoadEvent ev, gpointer d) {
  (void)d;
  if (ev == WEBKIT_LOAD_COMMITTED) {
    webkit_web_view_set_background_color(v, &(GdkRGBA){0.0f, 0.0f, 0.0f, 0.0f});
    if (g_err_page) {
      g_err_page = FALSE;
      // Known transparent (it carries the meta): no white flash per 5 s retry while the window already shows. Not yet
      // mapped (cold start with the service down): white first, the FINISHED check clears it after the first frame.
      if (gtk_widget_get_mapped(g_win)) {
        g_meta_gen++;
        g_meta_clear = TRUE;
        bg_paint(TRUE);
        return;
      }
    } else if (g_retry) { g_source_remove(g_retry); g_retry = 0; } // a real page committed (Ctrl+R / F5 / --url): no retry of it
    g_meta_clear = FALSE; // until this page's FINISHED check says otherwise (bg_step from auto starts at what shows)
    // A pad level on a window that already shows: keep it (no white flash per navigation); first frame: white.
    if (g_bg >= 0 && g_framed) { bg_paint(FALSE); return; }
    gtk_widget_add_css_class(g_win, "light");
    gtk_widget_add_css_class(g_win, "background");
  } else if (ev == WEBKIT_LOAD_FINISHED) {
    webkit_web_view_evaluate_javascript(v, "!!document.querySelector('meta[name=\"webpanel-transparent\"]')", -1, NULL,
                                        NULL, NULL, on_transparent_meta, GUINT_TO_POINTER(++g_meta_gen));
  }
}

// Load errors would otherwise leave WebKit's blank light page with no hint (seen 2026-11-10: on-demand service down,
// 443 refused). Alternate HTML keeps the failing URI as the view's URI, so Ctrl+R / F5 retries it, and a 5 s timer
// retries network errors by itself until a page commits (the answers service is started on demand; 2026-12-08 the
// panel sat on the error page for hours after an idle stop). Measured 2026-12-08 (WebKitGTK 2.54.3): a <meta http-equiv=refresh>
// inside the alternate HTML never reloads the content URI (one load-failed in 12 s, no request to the server once it was
// up), hence the GLib timer. The page opts into the transparent window (webpanel-transparent) and paints a light veil
// with small black text (Diego 2026-12-08: translucent, only "No se pudo cargar", half the size).
static gboolean retry_load(gpointer d) {
  WebKitWebView *v = d;
  g_retry = 0;
  const char *cur = webkit_web_view_get_uri(v);
  if (g_retry_uri && cur && g_str_equal(cur, g_retry_uri)) webkit_web_view_load_uri(v, g_retry_uri); // still the error page
  return G_SOURCE_REMOVE;
}
static gboolean on_load_failed(WebKitWebView *v, WebKitLoadEvent ev, const char *uri, GError *e, gpointer d) {
  (void)ev; (void)d;
  if (g_error_matches(e, WEBKIT_NETWORK_ERROR, WEBKIT_NETWORK_ERROR_CANCELLED) ||
      g_error_matches(e, WEBKIT_POLICY_ERROR, WEBKIT_POLICY_ERROR_FRAME_LOAD_INTERRUPTED_BY_POLICY_CHANGE) ||
      g_error_matches(e, WEBKIT_MEDIA_ERROR, WEBKIT_MEDIA_ERROR_WILL_HANDLE_LOAD)) // media URL: WebKit reloads it itself
    return FALSE;
  g_debug("load failed: %s: %s [%s %d]", uri ? uri : "", e->message, g_quark_to_string(e->domain), e->code);
  g_err_page = TRUE;
  webkit_web_view_load_alternate_html(v,
      "<!doctype html><meta charset=utf-8><meta name=webpanel-transparent content=1>"
      "<style>html{background:rgba(255,255,255,.4);color:#000;font:7px sans-serif}body{margin:4px 8px}</style>"
      "<b>No se pudo cargar</b>", uri, NULL);
  g_free(g_retry_uri);
  g_retry_uri = g_strdup(uri);
  // Network errors only (a policy/MIME error would refetch a download every 5 s). Measured 2026-12-08: a refused
  // connection arrives as G_IO_ERROR (g-io-error-quark 39), not WEBKIT_NETWORK_ERROR.
  if (uri && !g_retry && (e->domain == G_IO_ERROR || e->domain == WEBKIT_NETWORK_ERROR))
    g_retry = g_timeout_add_seconds(5, retry_load, v);
  return TRUE;
}

// target=_blank / window.open: hand off to the default browser instead of spawning a second panel.
static GtkWidget *on_create(WebKitWebView *v, WebKitNavigationAction *a, gpointer d) {
  (void)v; (void)d;
  WebKitURIRequest *r = webkit_navigation_action_get_request(a);
  const char *uri = r ? webkit_uri_request_get_uri(r) : NULL;
  if (uri && *uri) g_app_info_launch_default_for_uri(uri, NULL, NULL);
  return NULL;
}

static void build_window(GtkApplication *app) {
  char *data = g_build_filename(g_get_user_data_dir(), "webpanel", NULL);
  char *cache = g_build_filename(g_get_user_cache_dir(), "webpanel", NULL);
  WebKitNetworkSession *ns = webkit_network_session_new(data, cache);
  char *jar = g_build_filename(data, "cookies.sqlite", NULL);
  webkit_cookie_manager_set_persistent_storage(webkit_network_session_get_cookie_manager(ns), jar,
                                               WEBKIT_COOKIE_PERSISTENT_STORAGE_SQLITE);
  g_free(jar); g_free(data); g_free(cache);
  webkit_web_context_set_cache_model(webkit_web_context_get_default(), WEBKIT_CACHE_MODEL_DOCUMENT_BROWSER);

  // WebKitGTK has no color-scheme API; it maps the GTK prefer-dark setting to prefers-color-scheme: dark.
  // GTK 4.20+ deprecates prefer-dark for gtk-interface-color-scheme and WebKit 2.54 reads both; set both so a
  // light desktop preference cannot win.
  GtkSettings *gs = gtk_settings_get_default();
  G_GNUC_BEGIN_IGNORE_DEPRECATIONS
  g_object_set(gs, "gtk-application-prefer-dark-theme", TRUE, NULL);
  G_GNUC_END_IGNORE_DEPRECATIONS
  if (g_object_class_find_property(G_OBJECT_GET_CLASS(gs), "gtk-interface-color-scheme"))
    g_object_set(gs, "gtk-interface-color-scheme", 2 /* GTK_INTERFACE_COLOR_SCHEME_DARK */, NULL);
  g_view = GTK_WIDGET(g_object_new(WEBKIT_TYPE_WEB_VIEW, "network-session", ns, NULL));
  g_object_unref(ns);
  g_signal_connect(g_view, "create", G_CALLBACK(on_create), NULL);
  g_signal_connect(g_view, "load-failed", G_CALLBACK(on_load_failed), NULL);
  // Dark only until the first page commits (measured 2026-11-10: an unstyled page keeps black text, unreadable on a dark
  // base); the error page paints its own veil. From the first commit on, on_load_changed owns the background.
  webkit_web_view_set_background_color(WEBKIT_WEB_VIEW(g_view), &(GdkRGBA){0.11f, 0.11f, 0.12f, 1.0f});
  g_signal_connect(g_view, "load-changed", G_CALLBACK(on_load_changed), NULL);
  g_zoom = cfg_read_double("zoom", 1.0);
  webkit_web_view_set_zoom_level(WEBKIT_WEB_VIEW(g_view), g_zoom);

  g_entry = gtk_entry_new();
  gtk_entry_set_placeholder_text(GTK_ENTRY(g_entry), "URL  (Enter = abrir y guardar, Esc = cerrar)");
  gtk_widget_set_hexpand(g_entry, TRUE);
  g_signal_connect(g_entry, "activate", G_CALLBACK(on_entry_activate), NULL);
  g_bar = g_entry;
  gtk_widget_set_valign(g_bar, GTK_ALIGN_START);
  gtk_widget_set_visible(g_bar, FALSE);

  GtkWidget *ov = gtk_overlay_new();
  gtk_overlay_set_child(GTK_OVERLAY(ov), g_view);
  gtk_overlay_add_overlay(GTK_OVERLAY(ov), g_bar);

  g_win = gtk_application_window_new(app);
  gtk_window_set_title(GTK_WINDOW(g_win), "webpanel");
  GtkCssProvider *cp = gtk_css_provider_new();
  // Hover outline (Diego 2026-11-12): a 1 px grey inset line only while the pointer is over the panel, as an inset
  // shadow so nothing in the layout moves; the transparent view otherwise leaves no visible window edge.
  gtk_css_provider_load_from_string(cp, "window.webpanel.light{background:#fff;}"
                                        "window.webpanel.hover{box-shadow:inset 0 0 0 1px #9a9a9a;}");
  gtk_style_context_add_provider_for_display(gdk_display_get_default(), GTK_STYLE_PROVIDER(cp),
                                             GTK_STYLE_PROVIDER_PRIORITY_APPLICATION);
  g_object_unref(cp);
  g_bgcss = gtk_css_provider_new();
  gtk_style_context_add_provider_for_display(gdk_display_get_default(), GTK_STYLE_PROVIDER(g_bgcss),
                                             GTK_STYLE_PROVIDER_PRIORITY_APPLICATION + 1);
  g_nobg = webkit_user_style_sheet_new("html,body{background:transparent!important}", WEBKIT_USER_CONTENT_INJECT_ALL_FRAMES,
                                       WEBKIT_USER_STYLE_LEVEL_USER, NULL, NULL);
  char *bgs = cfg_read("background"); // "auto" or 0..1 (0 is a real level: not cfg_read_double, which drops <= 0)
  double bv = bgs ? g_ascii_strtod(bgs, NULL) : -1;
  g_bg = (bv >= 0 && bv <= 1) ? bv : -1; // "auto", NaN, out of range, missing: auto
  g_free(bgs);
  bg_css(); // classes only once a page commits on a mapped window (on_load_changed / on_transparent_meta)
  gtk_widget_add_css_class(g_win, "webpanel");
  gtk_window_set_decorated(GTK_WINDOW(g_win), FALSE);
  gtk_window_set_default_size(GTK_WINDOW(g_win), 960, 720);
  gtk_window_set_child(GTK_WINDOW(g_win), ov);

  GtkEventController *mc = gtk_event_controller_motion_new();
  g_signal_connect(mc, "enter", G_CALLBACK(on_pointer_enter), NULL);
  g_signal_connect(mc, "leave", G_CALLBACK(on_pointer_leave), NULL);
  gtk_widget_add_controller(g_win, mc);
  GtkEventController *kc = gtk_event_controller_key_new();
  gtk_event_controller_set_propagation_phase(kc, GTK_PHASE_CAPTURE);
  g_signal_connect(kc, "key-pressed", G_CALLBACK(on_key), NULL);
  gtk_widget_add_controller(g_win, kc);

  g_opacity = CLAMP(cfg_read_double("opacity", DEFAULT_OPACITY), OPACITY_MIN, 1.0);
  g_signal_connect(g_win, "map", G_CALLBACK(on_map), NULL);
  g_signal_connect(g_win, "close-request", G_CALLBACK(on_close_request), NULL);
  watch_events();

  char *url = cfg_read("url");
  if (url) { webkit_web_view_load_uri(WEBKIT_WEB_VIEW(g_view), url); g_free(url); }
  gtk_window_present(GTK_WINDOW(g_win));

}

static double rel_or_abs(const char *s, double cur) {
  double v = g_ascii_strtod(s, NULL);
  return (s[0] == '+' || s[0] == '-') ? cur + v : v;
}

static int n_opts(GVariantDict *o) {
  static const char *const k[] = {"url", "opacity", "zoom", "show-url", "status", "bg"};
  int n = 0;
  for (unsigned i = 0; i < G_N_ELEMENTS(k); i++) n += g_variant_dict_contains(o, k[i]);
  return n;
}

static int on_cmdline(GApplication *app, GApplicationCommandLine *cl, gpointer d) {
  (void)d;
  GVariantDict *o = g_application_command_line_get_options_dict(cl);
  gboolean status = g_variant_dict_contains(o, "status");
  const char *fd = NULL;
  g_variant_dict_lookup(o, "bg", "&s", &fd);
  if (fd && g_strcmp0(fd, "up") && g_strcmp0(fd, "down") && g_strcmp0(fd, "auto")) {
    g_application_command_line_printerr(cl, "webpanel: --bg up|down|auto\n");
    return 2;
  }
  int n = n_opts(o);
  if (!g_win && n && n == status + (fd != NULL)) {
    g_application_command_line_printerr(cl, "webpanel: not running\n");
    return 1;
  }
  gboolean fresh = !g_win;
  if (fresh) build_window(GTK_APPLICATION(app));
  // Plain `webpanel` (rofi/.desktop) against a running instance raises it; option-only calls leave focus alone.
  else if (n == 0) gtk_window_present(GTK_WINDOW(g_win));
  // --show-url from a key binding: the panel is usually unfocused (or in the scratchpad), and the bar is useless
  // without keyboard focus. gtk_window_present has no xdg-activation token here, so ask sway; `focus` on a
  // scratchpad window also shows it (the hidden->shown path in save_geometry re-places it).
  else if (g_variant_dict_contains(o, "show-url")) sway_cmd("focus");
  const char *s;
  if (g_variant_dict_lookup(o, "url", "&s", &s)) load_url(s);
  if (g_variant_dict_lookup(o, "opacity", "&s", &s)) set_opacity(rel_or_abs(s, g_opacity));
  if (fd) { if (fd[0] == 'a') bg_set(-1); else bg_step(fd[0] == 'u'); }
  if (g_variant_dict_lookup(o, "zoom", "&s", &s)) set_zoom(rel_or_abs(s, g_zoom));
  if (g_variant_dict_contains(o, "show-url") || !webkit_web_view_get_uri(WEBKIT_WEB_VIEW(g_view))) bar_show(TRUE);
  if (status) {
    const char *u = webkit_web_view_get_uri(WEBKIT_WEB_VIEW(g_view));
    char b[16];
    if (g_bg < 0) g_strlcpy(b, "auto", sizeof b); else g_snprintf(b, sizeof b, "%.2f", g_bg);
    g_application_command_line_print(cl, "url=%s\nopacity=%.2f\nbg=%s\nzoom=%.2f\n", u ? u : "", g_opacity, b, g_zoom);
  }
  return 0;
}

int main(int argc, char **argv) {
  g_cfg_dir = g_build_filename(g_get_user_config_dir(), "webpanel", NULL);
  g_snprintf(g_crit, sizeof g_crit, "[app_id=\"^%s$\" pid=%d]", APP_ID, (int)getpid());
  g_snprintf(g_pidkey, sizeof g_pidkey, "\"pid\": %d,", (int)getpid());
  g_mkdir_with_parents(g_cfg_dir, 0700);
  GtkApplication *app = gtk_application_new(APP_ID, G_APPLICATION_HANDLES_COMMAND_LINE);
  const GOptionEntry opts[] = {
    {"url", 'u', 0, G_OPTION_ARG_STRING, NULL, "Load URL and remember it", "URL"},
    {"opacity", 'o', 0, G_OPTION_ARG_STRING, NULL, "Window opacity 0.1-1 (+0.05 / -0.05 relative), remembered", "V"},
    {"zoom", 'z', 0, G_OPTION_ARG_STRING, NULL, "Page zoom (+0.1 / -0.1 relative), remembered", "V"},
    {"show-url", 0, 0, G_OPTION_ARG_NONE, NULL, "Open the URL bar", NULL},
    {"bg", 0, 0, G_OPTION_ARG_STRING, NULL, "Background step (text stays): up | down (0 = text only) | auto (the page decides), remembered", "up|down|auto"},
    {"status", 0, 0, G_OPTION_ARG_NONE, NULL, "Print url/opacity/bg/zoom", NULL},
    {NULL, 0, 0, 0, NULL, NULL, NULL}};
  g_application_add_main_option_entries(G_APPLICATION(app), opts);
  g_signal_connect(app, "command-line", G_CALLBACK(on_cmdline), NULL);
  int rc = g_application_run(G_APPLICATION(app), argc, argv);
  g_object_unref(app);
  return rc;
}
