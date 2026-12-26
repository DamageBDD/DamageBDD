/*
 * ERM greetd authentication helper.
 *
 * Security boundary:
 *   - argv: username + opaque session id only
 *   - owns GREETD_SOCK and all PAM responses
 *   - secret text is held only by GtkPasswordEntry/native heap
 *   - stdout emits fixed state/error tokens only
 *   - session command is fixed; no shell and no UI supplied argv
 */
#define _GNU_SOURCE
#include <gtk/gtk.h>
#include "erm_dm_keyboard.h"
#include "gtknode4/erm_virtual_keyboard.h"
#include <glib-unix.h>
#include <sys/prctl.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <sys/resource.h>
#include <sys/time.h>
#include <stdint.h>
#include <poll.h>
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define MAX_FRAME (1024U * 1024U)
#define MAX_RESPONSE 4096U

static int fd = -1;
static GtkWidget *prompt_window;
static GtkWidget *prompt_entry;
static GMainLoop *prompt_loop;
static guint keyboard_watch;
static int prompt_cancelled;
static int parent_cancelled;
static int awaiting_cancel_ack;
static int starting_session;

static void emit(const char *s) { fputs(s, stdout); fputc('\n', stdout); fflush(stdout); }
static void wipe(void *p, size_t n) { volatile unsigned char *v = p; while (n--) *v++ = 0; }

static int valid_id(const char *s) {
  size_t n = strlen(s); if (!n || n > 64) return 0;
  for (size_t i=0;i<n;i++) { unsigned char c=s[i];
    if (!((c>='a'&&c<='z')||(c>='A'&&c<='Z')||(c>='0'&&c<='9')||c=='_'||c=='-')) return 0;
  }
  return 1;
}

static int write_all(int f, const void *buf, size_t n) {
  const unsigned char *p = buf;
  while (n) { ssize_t r = write(f,p,n); if (r < 0) { if(errno==EINTR) continue; return -1; } p += r; n -= (size_t)r; }
  return 0;
}
static int read_all(int f, void *buf, size_t n) {
  unsigned char *p = buf;
  while (n) {
    /* Cancellation must also work while greetd/PAM is processing a reply,
     * not just while a GTK prompt runs its main loop. */
    struct pollfd ready[2]={{f,POLLIN,0},{STDIN_FILENO,POLLIN|POLLHUP,0}};
    int watch_parent = !awaiting_cancel_ack && !starting_session;
    int pr=poll(ready,watch_parent ? 2 : 1,30000);
    if(pr<0){if(errno==EINTR)continue;return -1;}
    if(pr==0){errno=ETIMEDOUT;return -1;}
    if(watch_parent && (ready[1].revents & (POLLIN|POLLHUP|POLLERR|POLLNVAL))){
      if(ready[1].revents & POLLIN){char discard[32];ssize_t count=read(STDIN_FILENO,discard,sizeof discard);(void)count;}
      parent_cancelled=1;errno=ECANCELED;return -1;
    }
    if(!(ready[0].revents & POLLIN))return -1;
    ssize_t r = read(f,p,n); if (r == 0) return -1;
    if (r < 0) { if(errno==EINTR) continue; return -1; }
    p += r; n -= (size_t)r;
  }
  return 0;
}

static int send_json(const char *json) {
  /* greetd IPC uses a native-endian unsigned 32-bit length. */
  uint32_t n = (uint32_t)strlen(json);
  if (write_all(fd,&n,sizeof n) || write_all(fd,json,n)) return -1;
  return 0;
}
static char *recv_json(void) {
  uint32_t n=0; if (read_all(fd,&n,sizeof n)) return NULL;
  if (!n || n > MAX_FRAME) return NULL;
  char *b = calloc(1,(size_t)n+1); if(!b) return NULL;
  if (read_all(fd,b,n)) { free(b); return NULL; }
  b[n]='\0'; return b;
}

static char *json_escape(const char *s) {
  size_t n = strlen(s), cap = n*6 + 1; char *o = malloc(cap); if(!o) return NULL; char *p=o;
  for (size_t i=0;i<n;i++) { unsigned char c=s[i];
    switch(c) {
      case '"': *p++='\\';*p++='"';break; case '\\':*p++='\\';*p++='\\';break;
      case '\b':*p++='\\';*p++='b';break; case '\f':*p++='\\';*p++='f';break;
      case '\n':*p++='\\';*p++='n';break; case '\r':*p++='\\';*p++='r';break; case '\t':*p++='\\';*p++='t';break;
      default: if(c<0x20){ sprintf(p,"\\u%04x",c); p+=6; } else *p++=(char)c;
    }
  }
  *p='\0'; return o;
}

static int field_eq(const char *j, const char *key, const char *value) {
  char needle[128];
  if (snprintf(needle, sizeof needle, "\"%s\"", key) >= (int)sizeof needle) return 0;
  const char *p = strstr(j, needle); if (!p) return 0;
  p += strlen(needle);
  while (*p==' '||*p=='\t'||*p=='\r'||*p=='\n') p++;
  if (*p++ != ':') return 0;
  while (*p==' '||*p=='\t'||*p=='\r'||*p=='\n') p++;
  if (*p++ != '"') return 0;
  size_t n=strlen(value);
  return strncmp(p,value,n)==0 && p[n]=='"';
}

static char *field_string(const char *j, const char *key) {
  char needle[128];
  if (snprintf(needle,sizeof needle,"\"%s\"",key) >= (int)sizeof needle) return NULL;
  const char *p=strstr(j,needle);
  if(!p) return NULL;
  p+=strlen(needle);
  while(*p==' '||*p=='\t'||*p=='\r'||*p=='\n') p++;
  if(*p++!=':') return NULL;
  while(*p==' '||*p=='\t'||*p=='\r'||*p=='\n') p++;
  if(*p++!='"') return NULL;
  size_t cap=strlen(p)+1;
  char *o=malloc(cap);
  if(!o) return NULL;
  char *q=o;
  while(*p && *p!='"') {
    if(*p!='\\'){*q++=*p++;continue;}
    p++; if(!*p)break;
    switch(*p++){
      case '"':*q++='"';break; case '\\':*q++='\\';break; case '/':*q++='/';break;
      case 'b':*q++='\b';break; case 'f':*q++='\f';break; case 'n':*q++='\n';break;
      case 'r':*q++='\r';break; case 't':*q++='\t';break;
      case 'u': if(strlen(p)>=4){*q++='?';p+=4;} break;
      default:*q++='?';break;
    }
  }
  *q='\0'; return o;
}

static void submit_clicked(GtkButton *b, gpointer data) { (void)b;(void)data; prompt_cancelled=0; if(prompt_loop) g_main_loop_quit(prompt_loop); }
static void cancel_clicked(GtkButton *b, gpointer data) { (void)b;(void)data; prompt_cancelled=1; if(prompt_loop) g_main_loop_quit(prompt_loop); }
static void entry_activate(GtkWidget *e, gpointer data) { (void)e;(void)data; prompt_cancelled=0; if(prompt_loop) g_main_loop_quit(prompt_loop); }
static gboolean prompt_closed(GtkWindow *w, gpointer data) {
  (void)w;(void)data; prompt_cancelled=1;
  if(prompt_loop) g_main_loop_quit(prompt_loop);
  return TRUE;
}
static gboolean parent_input(gint source, GIOCondition condition, gpointer data) {
  (void)data;
  char buf[32];
  if (condition & (G_IO_IN|G_IO_HUP|G_IO_ERR)) {
    if(condition & G_IO_IN) { ssize_t count=read(source,buf,sizeof buf); (void)count; }
    parent_cancelled=1;
    prompt_cancelled=1;
    if(prompt_loop) g_main_loop_quit(prompt_loop);
  }
  return G_SOURCE_CONTINUE;
}

enum prompt_kind { PROMPT_SECRET, PROMPT_VISIBLE, PROMPT_INFO, PROMPT_ERROR };

static void install_prompt_style(void) {
  static const char css[] =
    "window.erm-auth { background-color: #f1f5f1; color: #18332e; }"
    ".erm-auth .auth-card { background-color: white; border: 1px solid #b9cfc6;"
    " border-radius: 18px; padding: 24px; }"
    ".erm-auth .auth-title { font-size: 23px; font-weight: 600; color: #18332e; }"
    ".erm-auth .auth-label { color: #4d645c; }"
    ".erm-auth .auth-input { background-color: white; color: #18332e;"
    " border: 1px solid #819b91; border-radius: 10px; padding: 6px 10px;"
    " min-height: 30px; }"
    ".erm-auth .auth-input:focus-within { outline: 2px solid #146552; outline-offset: 1px; }"
    ".erm-auth button { background-image: none; box-shadow: none; text-shadow: none;"
    " border-radius: 10px; min-height: 32px; padding: 3px 14px; }"
    ".erm-auth button.auth-back { background-color: white; color: #18332e; border: 1px solid #b9cfc6; }"
    ".erm-auth button.auth-back:hover { background-color: #f1f5f1; }"
    ".erm-auth button.auth-continue { background-color: #146552; color: white; border: 1px solid #146552; }"
    ".erm-auth button.auth-continue:hover { background-color: #0d5141; }"
    ".erm-auth button:focus-visible { outline: 2px solid #146552; outline-offset: 2px; }";
  GtkCssProvider *provider = gtk_css_provider_new();
#if GTK_CHECK_VERSION(4, 12, 0)
  gtk_css_provider_load_from_string(provider, css);
#else
  gtk_css_provider_load_from_data(provider, css, -1);
#endif
  gtk_style_context_add_provider_for_display(gdk_display_get_default(),
    GTK_STYLE_PROVIDER(provider), GTK_STYLE_PROVIDER_PRIORITY_APPLICATION);
  g_object_unref(provider);
}

static gboolean prompt_key(GtkEventControllerKey *controller, guint keyval,
                           guint keycode, GdkModifierType state, gpointer data) {
  (void)controller; (void)keycode; (void)state; (void)data;
  if (keyval != GDK_KEY_Escape) return FALSE;
  cancel_clicked(NULL, NULL);
  return TRUE;
}

/* Re-evaluate a detached keyboard even if the entry never lost focus.
 * Only a focused field with a detected keyboard re-arms this timeout. */
static gboolean prompt_check_detach(gpointer data) {
  (void)data;
  keyboard_watch = 0;
  erm_vk_reset(prompt_entry);
  return G_SOURCE_REMOVE;
}

static gboolean prompt_auto_show(void) {
  enum erm_dm_keyboard_policy policy =
      erm_dm_keyboard_policy(g_getenv("ERM_VIRTUAL_KEYBOARD"), "/sys/class/input");
  if (policy == DM_KB_ATTACHED && !keyboard_watch)
    keyboard_watch = g_timeout_add_seconds(2, prompt_check_detach, NULL);
  return policy == DM_KB_SHOW;
}

static void prompt_toggle_keyboard(GtkButton *button, gpointer data) {
  (void)button;
  GtkWidget *entry = data;
  ErmKeyboard *kb = erm_vk_for(entry);
  if (!kb) return;
  gboolean hide = gtk_widget_get_visible(kb->panel);
  if (erm_vk_field(kb->shell) != entry) {
    /* Tabbing to the button and back must not select the whole response. */
    GtkEditable *delegate = gtk_editable_get_delegate(GTK_EDITABLE(entry));
    if (GTK_IS_TEXT(delegate)) gtk_text_grab_focus_without_selecting(GTK_TEXT(delegate));
    else gtk_widget_grab_focus(entry);
  }
  if (hide) erm_vk_show(kb, NULL);
  else if (!gtk_widget_get_visible(kb->panel) && erm_vk_field(kb->shell) == entry)
    erm_vk_show(kb, entry);
}

/* Keep the button in sync with focus changes and the keyboard's own ⌄ key. */
static void prompt_keyboard_visibility(GtkWidget *panel, GParamSpec *spec, gpointer button) {
  (void)spec;
  gboolean shown = gtk_widget_get_visible(panel);
  if (shown) g_clear_handle_id(&keyboard_watch, g_source_remove);
  gtk_button_set_label(GTK_BUTTON(button), shown ? "Hide keyboard" : "Show keyboard");
  GtkRoot *root = gtk_widget_get_root(panel);
  if (!GTK_IS_WINDOW(root)) return;
  int height = shown ? 640 : -1;
  GdkSurface *surface = gtk_native_get_surface(GTK_NATIVE(root));
  if (shown && surface) {
    GdkMonitor *monitor = gdk_display_get_monitor_at_surface(gtk_widget_get_display(panel), surface);
    if (monitor) {
      GdkRectangle bounds;
      gdk_monitor_get_geometry(monitor, &bounds);
      height = MIN(height, bounds.height);
    }
  }
  gtk_window_set_default_size(GTK_WINDOW(root), 360, height);
}

static char *prompt(const char *message, enum prompt_kind kind) {
  gboolean needs_input = kind == PROMPT_SECRET || kind == PROMPT_VISIBLE;
  const char *title = needs_input ? "Verify your sign-in" :
                      kind == PROMPT_ERROR ? "Sign-in needs attention" : "Sign-in information";
  prompt_cancelled = 0;
  prompt_window = gtk_window_new();
  gtk_window_set_title(GTK_WINDOW(prompt_window), title);
  gtk_window_set_modal(GTK_WINDOW(prompt_window), TRUE);
  gtk_window_set_default_size(GTK_WINDOW(prompt_window), 360, -1);
  gtk_window_set_decorated(GTK_WINDOW(prompt_window), FALSE);
  gtk_widget_add_css_class(prompt_window, "erm-auth");

  GtkWidget *box = gtk_box_new(GTK_ORIENTATION_VERTICAL, 10);
  gtk_widget_add_css_class(box, "auth-card");
  gtk_widget_set_margin_top(box, 12);
  gtk_widget_set_margin_bottom(box, 12);
  gtk_widget_set_margin_start(box, 12);
  gtk_widget_set_margin_end(box, 12);

  GtkWidget *heading = gtk_label_new(title);
  gtk_label_set_wrap(GTK_LABEL(heading), TRUE);
  gtk_widget_add_css_class(heading, "auth-title");
  gtk_label_set_xalign(GTK_LABEL(heading), 0.0f);
  gtk_box_append(GTK_BOX(box), heading);

  GtkWidget *label = gtk_label_new(message && *message ? message :
                                   needs_input ? "Authentication response" : "Continue to sign in.");
  gtk_widget_add_css_class(label, "auth-label");
  gtk_label_set_wrap(GTK_LABEL(label), TRUE);
  gtk_label_set_wrap_mode(GTK_LABEL(label), PANGO_WRAP_WORD_CHAR);
  gtk_label_set_xalign(GTK_LABEL(label), 0.0f);
  gtk_box_append(GTK_BOX(box), label);
  GtkWidget *keyboard = NULL;
  if (needs_input) {
    prompt_entry = kind == PROMPT_SECRET ? gtk_password_entry_new() : gtk_entry_new();
    gtk_widget_add_css_class(prompt_entry, "auth-input");
    gtk_accessible_update_relation(GTK_ACCESSIBLE(prompt_entry),
                                   GTK_ACCESSIBLE_RELATION_LABELLED_BY, label, NULL, -1);
    gtk_box_append(GTK_BOX(box), prompt_entry);
    g_signal_connect(prompt_entry, "activate", G_CALLBACK(entry_activate), NULL);
    keyboard = gtk_button_new_with_label("Show keyboard");
    gtk_widget_add_css_class(keyboard, "auth-back");
    gtk_widget_set_focus_on_click(keyboard, FALSE);
    gtk_widget_set_size_request(keyboard, -1, 44);
    gtk_box_append(GTK_BOX(box), keyboard);
    g_signal_connect_object(keyboard, "clicked", G_CALLBACK(prompt_toggle_keyboard), prompt_entry, 0);
  }

  GtkWidget *row = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 8);
  GtkWidget *cancel = gtk_button_new_with_label("Cancel");
  GtkWidget *ok = gtk_button_new_with_label("Continue");
  if (needs_input || erm_vk_enabled()) {
    gtk_widget_set_size_request(cancel, -1, 48);
    gtk_widget_set_size_request(ok, -1, 48);
  }
  gtk_widget_set_halign(row, GTK_ALIGN_END);
  gtk_widget_set_margin_top(row, 8);
  gtk_widget_add_css_class(cancel, "auth-back");
  gtk_widget_add_css_class(ok, "auth-continue");
  gtk_box_append(GTK_BOX(row), cancel);
  gtk_box_append(GTK_BOX(row), ok);
  gtk_box_append(GTK_BOX(box), row);
  g_signal_connect(ok, "clicked", G_CALLBACK(submit_clicked), NULL);
  g_signal_connect(cancel, "clicked", G_CALLBACK(cancel_clicked), NULL);
  g_signal_connect(prompt_window, "close-request", G_CALLBACK(prompt_closed), NULL);
  GtkEventController *keys = gtk_event_controller_key_new();
  g_signal_connect(keys, "key-pressed", G_CALLBACK(prompt_key), NULL);
  gtk_widget_add_controller(prompt_window, keys);
  gtk_window_set_default_widget(GTK_WINDOW(prompt_window), ok);
  /* Even a visible PAM challenge (for example a second factor) is private. */
  GtkWindow *win = GTK_WINDOW(prompt_window);
  gtk_window_set_child(win, needs_input ? erm_vk_wrap(win, box, TRUE, NULL) : box);
  if (needs_input) {
    ErmKeyboard *kb = erm_vk_for(prompt_entry);
    kb->auto_show = prompt_auto_show;
    g_signal_connect_object(kb->panel, "notify::visible", G_CALLBACK(prompt_keyboard_visibility),
                            keyboard, 0);
    GtkEditable *text = gtk_editable_get_delegate(GTK_EDITABLE(prompt_entry));
    if (GTK_IS_TEXT(text))
      gtk_text_set_input_hints(GTK_TEXT(text), GTK_INPUT_HINT_PRIVATE |
                               GTK_INPUT_HINT_NO_SPELLCHECK | GTK_INPUT_HINT_NO_EMOJI);
    erm_vk_watch(prompt_entry);
  }
  gtk_window_set_focus(GTK_WINDOW(prompt_window), needs_input ? prompt_entry : ok);
  gtk_window_present(GTK_WINDOW(prompt_window));
  if (needs_input) erm_vk_reset(prompt_entry);
  emit("state:prompt");
  guint input_watch=g_unix_fd_add(STDIN_FILENO,G_IO_IN|G_IO_HUP|G_IO_ERR,parent_input,NULL);
  prompt_loop=g_main_loop_new(NULL,FALSE); g_main_loop_run(prompt_loop); g_main_loop_unref(prompt_loop); prompt_loop=NULL;
  g_clear_handle_id(&keyboard_watch, g_source_remove);
  if(input_watch) g_source_remove(input_watch);
  char *out = NULL;
  if (prompt_entry) {
    if (!prompt_cancelled) {
      const char *response = gtk_editable_get_text(GTK_EDITABLE(prompt_entry));
      if (strlen(response) <= MAX_RESPONSE) out = g_strdup(response);
    }
    gtk_editable_set_text(GTK_EDITABLE(prompt_entry), "");
  }
  gtk_window_destroy(GTK_WINDOW(prompt_window));
  prompt_window = NULL;
  prompt_entry = NULL;
  return out;
}

static int connect_greetd(void) {
  const char *path=getenv("GREETD_SOCK"); if(!path || !*path) return -1;
  int s=socket(AF_UNIX,SOCK_STREAM|SOCK_CLOEXEC,0); if(s<0) return -1;
  struct timeval timeout={30,0};
  if(setsockopt(s,SOL_SOCKET,SO_RCVTIMEO,&timeout,sizeof timeout)<0 ||
     setsockopt(s,SOL_SOCKET,SO_SNDTIMEO,&timeout,sizeof timeout)<0){close(s);return -1;}
  struct sockaddr_un a; memset(&a,0,sizeof a); a.sun_family=AF_UNIX;
  if(strlen(path)>=sizeof(a.sun_path)){close(s);return -1;} strcpy(a.sun_path,path);
  if(connect(s,(struct sockaddr*)&a,sizeof a)<0){close(s);return -1;} return s;
}

static int cancel_session(void) {
  /* greetd's session context is shared across its client connections. A fresh
   * cancellation connection has no partially consumed authentication frame,
   * so its success reply is an unambiguous acknowledgement before retry. */
  int auth_fd=fd, cancel_fd=connect_greetd(), ok=0;
  if(cancel_fd<0)return -1;
  fd=cancel_fd; awaiting_cancel_ack=1;
  if(send_json("{\"type\":\"cancel_session\"}")==0){
    char *reply=recv_json();
    if(reply){ok=field_eq(reply,"type","success");free(reply);}
  }
  awaiting_cancel_ack=0; fd=auth_fd; close(cancel_fd);
  return ok ? 0 : -1;
}

static int auth_flow(const char *username,const char *session_id) {
  char *u=json_escape(username); if(!u) return 1;
  size_t sz=strlen(u)+64; char *req=malloc(sz); if(!req){free(u);return 1;}
  snprintf(req,sz,"{\"type\":\"create_session\",\"username\":\"%s\"}",u); free(u);
  if(send_json(req)){free(req);return 1;} free(req);
  emit("state:authenticating");

  for(;;){
    char *j=recv_json(); if(!j) return 1;
    if(field_eq(j,"type","success")) { free(j); break; }
    if(field_eq(j,"type","error")) {
      int auth=field_eq(j,"error_type","auth_error"); free(j); emit(auth?"error:auth_failed":"error:greetd"); return auth?2:1;
    }
    if(!field_eq(j,"type","auth_message")){free(j);emit("error:protocol");return 1;}
    int secret=field_eq(j,"auth_message_type","secret");
    int visible=field_eq(j,"auth_message_type","visible");
    int info=field_eq(j,"auth_message_type","info");
    int error=field_eq(j,"auth_message_type","error");
    char *message=field_string(j,"auth_message");
    free(j);
    if(info||error){
      prompt(message, error ? PROMPT_ERROR : PROMPT_INFO);
      free(message);
      if(prompt_cancelled)return 3;
      if(send_json("{\"type\":\"post_auth_message_response\"}")) return 1;
      continue;
    }
    if(!(secret||visible)){free(message);emit("error:protocol");return 1;}
    char *ans=prompt(message ? message : (secret ? "Password" : "Authentication response"),
                     secret ? PROMPT_SECRET : PROMPT_VISIBLE);
    free(message);
    if(!ans)return 3;
    char *e=json_escape(ans); wipe(ans,strlen(ans)); g_free(ans); if(!e)return 1;
    size_t rs=strlen(e)+96; char *r=malloc(rs); if(!r){wipe(e,strlen(e));free(e);return 1;}
    snprintf(r,rs,"{\"type\":\"post_auth_message_response\",\"response\":\"%s\"}",e);
    wipe(e,strlen(e));free(e); int wr=send_json(r); wipe(r,strlen(r));free(r); if(wr) return 1;
    emit("state:authenticating");
  }

  char *sid=json_escape(session_id); if(!sid) return 1;
  size_t ns=strlen(sid)+512; char *start=malloc(ns); if(!start){free(sid);return 1;}
  snprintf(start,ns,
    "{\"type\":\"start_session\",\"cmd\":[\"/usr/lib/erm-session/bin/erm_session\",\"foreground\"],"
    "\"env\":[\"ERM_SESSION_ID=%s\",\"XDG_SESSION_TYPE=x11\"]}",sid);
  /* Once StartSession is sent, finish that committed handoff. A late cancel
   * must not strand greetd after it has accepted the authenticated command. */
  starting_session=1;
  free(sid); if(send_json(start)){free(start);return 1;} free(start);
  char *reply=recv_json(); if(!reply) return 1;
  int ok=field_eq(reply,"type","success"); free(reply);
  if(!ok){emit("error:start_session");return 1;}
  emit("state:accepted"); return 0;
}

int main(int argc,char **argv){
  struct rlimit z={0,0}; setrlimit(RLIMIT_CORE,&z); prctl(PR_SET_DUMPABLE,0,0,0,0); prctl(PR_SET_PDEATHSIG,SIGTERM,0,0,0);
  if(argc!=3 || !valid_id(argv[2])){emit("error:arguments");return 64;}
  gtk_init();
  install_prompt_style();
  fd=connect_greetd(); if(fd<0){emit("error:greetd_socket");return 1;}
  int rc=auth_flow(argv[1],argv[2]);
  if(rc!=0 || parent_cancelled){
    /* A clean socket EOF is not greetd's CancelSession. Send the request
     * before reporting cancellation/closing so a subsequent login can start. */
    int cancelled=cancel_session()==0;
    if(rc==3 || parent_cancelled){
      emit(cancelled ? "state:cancelled" : "error:cancel_failed");
      rc=cancelled ? 3 : 1;
    }
  }
  close(fd); fd=-1; return rc;
}
