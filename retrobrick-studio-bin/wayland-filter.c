// Stands between a sandboxed program and the desktop's Wayland compositor.
//
//   wayland-filter desktop-socket new-socket app-id [title]
//
// Programs connect to new-socket, and only get to see the interfaces listed
// below: windows, drawing and input to their own windows. The clipboard, drag and
// drop, screen capture, virtual input, other programs' windows and everything
// unknown stay hidden, and asking for them anyway ends the connection.
//
// The connections it makes also carry a security context, so the compositor itself
// knows that they come from a sandbox. Without support for that, it does not start.
//
// With a title, it renames the window of the Xwayland that connects to it.

#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/prctl.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>
#include <wayland-client.h>

#include "security-context-v1.h"

static const char *const allowed[] = {
    "wl_compositor", "wl_subcompositor", "wl_shm", "wl_seat", "wl_output",
    // windows
    "xdg_wm_base", "xdg_wm_dialog_v1", "xdg_activation_v1", "xdg_toplevel_icon_manager_v1",
    "zxdg_decoration_manager_v1", "zxdg_output_manager_v1",
    // drawing
    "wp_alpha_modifier_v1", "wp_color_manager_v1", "wp_commit_timing_manager_v1",
    "wp_content_type_manager_v1", "wp_fifo_manager_v1", "wp_fractional_scale_manager_v1",
    "wp_linux_drm_syncobj_manager_v1", "wp_presentation", "wp_single_pixel_buffer_manager_v1",
    "wp_tearing_control_manager_v1", "wp_viewporter", "zwp_linux_dmabuf_v1",
    // input to its own windows
    "wp_cursor_shape_manager_v1", "wp_pointer_warp_v1", "zwp_pointer_constraints_v1",
    "zwp_pointer_gestures_v1", "zwp_relative_pointer_manager_v1", "zwp_tablet_manager_v2",
    "zwp_text_input_manager_v3",
};

enum { BUFFER = 1 << 18, MAX_FDS = 28, FD_QUEUE = 1024, MAX_IDS = 1 << 20, MAX_NAMES = 1 << 16 };

struct direction {
  int from, to;
  bool to_server;
  unsigned char in[BUFFER], out[2 * BUFFER];
  size_t in_size, out_size;
  int fds[FD_QUEUE];
  size_t fd_count;
};

static uint8_t registries[MAX_IDS / 8]; // objects that are a wl_registry
static uint8_t names[MAX_NAMES / 8];    // globals that the program may use
static const char *app_id, *title;

static bool get(const uint8_t *set, uint32_t bit, uint32_t size) {
  return bit < size && (set[bit / 8] >> (bit % 8) & 1);
}

static bool is_allowed(const char *interface) {
  for (size_t i = 0; i < sizeof allowed / sizeof *allowed; i++)
    if (!strcmp(interface, allowed[i]))
      return true;
  return false;
}

static _Noreturn void fail(const char *what) {
  fprintf(stderr, "wayland-filter: %s\n", what);
  exit(1);
}

static uint32_t word(const unsigned char *at) {
  uint32_t value;
  memcpy(&value, at, 4);
  return value;
}

static void append(struct direction *d, const void *data, size_t size) {
  if (d->out_size + size > sizeof d->out)
    fail("buffer full");
  memcpy(d->out + d->out_size, data, size);
  d->out_size += size;
}

// Replaces a message whose only argument is a string.
static void append_string(struct direction *d, uint32_t object, uint32_t opcode, const char *text) {
  unsigned char message[512] = {0};
  uint32_t length = strlen(text) + 1, padded = (length + 3) & ~3u, size = 12 + padded;
  if (size > sizeof message)
    fail("title too long");
  uint32_t header[3] = {object, size << 16 | opcode, length};
  memcpy(message, header, sizeof header);
  memcpy(message + 12, text, length);
  append(d, message, size);
}

static void handle(struct direction *d, const unsigned char *message, uint32_t size) {
  uint32_t object = word(message), opcode = word(message + 4) & 0xffff;
  const unsigned char *args = message + 8;

  if (d->to_server) {
    if (object == 1 && opcode == 1) { // wl_display.get_registry
      if (size != 12 || word(args) >= MAX_IDS)
        fail("bad registry");
      registries[word(args) / 8] |= 1 << (word(args) % 8);
    } else if (get(registries, object, MAX_IDS)) { // wl_registry.bind
      if (size < 12 || !get(names, word(args), MAX_NAMES))
        fail("the program asked for something that is hidden from it");
    } else if (title && size >= 16 && word(args) >= 1 && word(args) <= size - 12 &&
               args[4 + word(args) - 1] == 0) {
      const char *text = (const char *)args + 4;
      if (!strcmp(text, "org.freedesktop.Xwayland")) {
        append_string(d, object, opcode, app_id);
        return;
      }
      if (!strncmp(text, "Xwayland on :", 13)) {
        append_string(d, object, opcode, title);
        return;
      }
    }
  } else if (get(registries, object, MAX_IDS)) {
    if (size < 12)
      fail("bad event");
    uint32_t name = word(args);
    if (opcode == 0) { // wl_registry.global
      if (size < 20 || word(args + 4) < 1 || word(args + 4) > size - 20 || args[8 + word(args + 4) - 1] != 0)
        fail("bad event");
      if (name >= MAX_NAMES || !is_allowed((const char *)args + 8))
        return;
      names[name / 8] |= 1 << (name % 8);
    } else if (!get(names, name, MAX_NAMES)) { // wl_registry.global_remove
      return;
    }
  }
  append(d, message, size);
}

static bool receive(struct direction *d) {
  char control[CMSG_SPACE(253 * sizeof(int))];
  struct iovec data = {d->in + d->in_size, sizeof d->in - d->in_size};
  struct msghdr header = {.msg_iov = &data, .msg_iovlen = 1, .msg_control = control, .msg_controllen = sizeof control};
  ssize_t count = recvmsg(d->from, &header, MSG_DONTWAIT | MSG_CMSG_CLOEXEC);
  if (count < 0 && (errno == EAGAIN || errno == EINTR))
    return true;
  if (count <= 0 || header.msg_flags & MSG_CTRUNC)
    return false;
  d->in_size += count;

  for (struct cmsghdr *c = CMSG_FIRSTHDR(&header); c; c = CMSG_NXTHDR(&header, c)) {
    if (c->cmsg_level != SOL_SOCKET || c->cmsg_type != SCM_RIGHTS)
      continue;
    size_t fds = (c->cmsg_len - CMSG_LEN(0)) / sizeof(int);
    if (d->fd_count + fds > FD_QUEUE)
      fail("too many file descriptors");
    memcpy(d->fds + d->fd_count, CMSG_DATA(c), fds * sizeof(int));
    d->fd_count += fds;
  }

  size_t at = 0;
  while (d->in_size - at >= 8) {
    uint32_t size = word(d->in + at + 4) >> 16;
    if (size < 8 || size % 4)
      fail("bad message");
    if (d->in_size - at < size)
      break;
    handle(d, d->in + at, size);
    at += size;
  }
  memmove(d->in, d->in + at, d->in_size - at);
  d->in_size -= at;
  return true;
}

static bool flush(struct direction *d) {
  while (d->out_size) {
    // file descriptors may arrive before the message they belong to, but not after
    size_t fds = d->fd_count < MAX_FDS ? d->fd_count : MAX_FDS;
    size_t size = d->fd_count > MAX_FDS ? 1 : d->out_size;
    char control[CMSG_SPACE(MAX_FDS * sizeof(int))] = {0};
    struct iovec data = {d->out, size};
    struct msghdr header = {.msg_iov = &data, .msg_iovlen = 1};
    if (fds) {
      header.msg_control = control;
      header.msg_controllen = CMSG_SPACE(fds * sizeof(int));
      struct cmsghdr *c = CMSG_FIRSTHDR(&header);
      c->cmsg_level = SOL_SOCKET;
      c->cmsg_type = SCM_RIGHTS;
      c->cmsg_len = CMSG_LEN(fds * sizeof(int));
      memcpy(CMSG_DATA(c), d->fds, fds * sizeof(int));
    }
    ssize_t count = sendmsg(d->to, &header, MSG_DONTWAIT | MSG_NOSIGNAL);
    if (count < 0)
      return errno == EAGAIN || errno == EINTR;
    for (size_t i = 0; i < fds; i++)
      close(d->fds[i]);
    d->fd_count -= fds;
    memmove(d->fds, d->fds + fds, d->fd_count * sizeof(int));
    d->out_size -= count;
    memmove(d->out, d->out + count, d->out_size);
  }
  return true;
}

static void relay(int client, int server) {
  static struct direction up, down;
  up.from = down.to = client;
  up.to = down.from = server;
  up.to_server = true;
  struct direction *both[] = {&up, &down};

  for (;;) {
    struct pollfd polls[2] = {{.fd = client}, {.fd = server}};
    for (int i = 0; i < 2; i++) {
      if (both[i]->out_size <= BUFFER)
        polls[i].events |= POLLIN;
      if (both[i]->out_size)
        polls[!i].events |= POLLOUT;
    }
    if (poll(polls, 2, -1) < 0) {
      if (errno == EINTR)
        continue;
      return;
    }
    for (int i = 0; i < 2; i++) {
      bool open = true;
      if (both[i]->out_size <= BUFFER && polls[i].revents & (POLLIN | POLLHUP | POLLERR))
        open = receive(both[i]);
      // pass on the last messages, which can hold an error, before hanging up
      if (!flush(both[i]) || !open)
        return;
    }
  }
}

static int new_socket(const char *path, struct sockaddr_un *address) {
  *address = (struct sockaddr_un){.sun_family = AF_UNIX};
  if (strlen(path) >= sizeof address->sun_path)
    fail("socket path too long");
  strcpy(address->sun_path, path);
  int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
  if (fd < 0)
    fail("socket");
  return fd;
}

static int listen_on(const char *path) {
  struct sockaddr_un address;
  int fd = new_socket(path, &address);
  if (bind(fd, (struct sockaddr *)&address, sizeof address) || listen(fd, 16))
    fail("cannot listen");
  return fd;
}

static void on_global(void *data, struct wl_registry *registry, uint32_t name, const char *interface,
                      uint32_t version) {
  (void)version;
  if (!strcmp(interface, wp_security_context_manager_v1_interface.name))
    *(struct wp_security_context_manager_v1 **)data =
        wl_registry_bind(registry, name, &wp_security_context_manager_v1_interface, 1);
}

static void on_global_remove(void *data, struct wl_registry *registry, uint32_t name) {
  (void)data, (void)registry, (void)name;
}

int main(int argc, char **argv) {
  if (argc != 4 && argc != 5)
    fail("usage: wayland-filter desktop-socket new-socket app-id [title]");
  app_id = argv[3];
  title = argv[4];
  prctl(PR_SET_DUMPABLE, 0);

  struct wl_display *display = wl_display_connect(argv[1]);
  if (!display)
    fail("cannot reach the desktop");
  struct wp_security_context_manager_v1 *manager = NULL;
  static const struct wl_registry_listener listener = {on_global, on_global_remove};
  wl_registry_add_listener(wl_display_get_registry(display), &listener, &manager);
  if (wl_display_roundtrip(display) < 0 || !manager)
    fail("this desktop does not support security contexts");

  const char *inner = "/tmp/security-context";
  int context_socket = listen_on(inner), alive[2];
  if (pipe2(alive, O_CLOEXEC))
    fail("pipe");
  struct wp_security_context_v1 *context =
      wp_security_context_manager_v1_create_listener(manager, context_socket, alive[1]);
  wp_security_context_v1_set_sandbox_engine(context, "io.github.imkylecat.aurko");
  wp_security_context_v1_set_app_id(context, app_id);
  wp_security_context_v1_set_instance_id(context, app_id);
  wp_security_context_v1_commit(context);
  if (wl_display_roundtrip(display) < 0)
    fail("the desktop refused the security context");
  close(alive[1]);
  close(context_socket);

  int server = listen_on(argv[2]);
  signal(SIGCHLD, SIG_IGN);
  for (;;) {
    struct pollfd polls[] = {{.fd = server, .events = POLLIN}, {.fd = wl_display_get_fd(display), .events = POLLIN}};
    if (poll(polls, 2, -1) < 0)
      continue;
    if (polls[1].revents && wl_display_dispatch(display) < 0)
      return 0; // the desktop is gone
    if (!(polls[0].revents & POLLIN))
      continue;
    int client = accept4(server, NULL, NULL, SOCK_CLOEXEC);
    if (client < 0)
      continue;
    if (fork() == 0) {
      close(server);
      struct sockaddr_un address;
      int upstream = new_socket(inner, &address);
      if (connect(upstream, (struct sockaddr *)&address, sizeof address))
        fail("cannot connect");
      relay(client, upstream);
      _exit(0);
    }
    close(client);
  }
}
