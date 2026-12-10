#define _GNU_SOURCE
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <linux/input.h>
#include <net/if.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/epoll.h>
#include <sys/inotify.h>
#include <sys/ioctl.h>
#include <time.h>
#include <unistd.h>

#include <linux/nl80211.h>
#include <netlink/genl/ctrl.h>
#include <netlink/genl/genl.h>
#include <netlink/netlink.h>

#define MAX_EPOLL_EVENTS 64
#define INPUT_DIR "/dev/input"

#define BITS_PER_LONG (sizeof(long) * 8)
#define NBITS(x) ((((x) - 1) / BITS_PER_LONG) + 1)
#define OFF(x) ((x) % BITS_PER_LONG)
#define LONG(x) ((x) / BITS_PER_LONG)
#define test_bit(bit, array) ((array[LONG(bit)] >> OFF(bit)) & 1)

static const char *get_input_dir(void) {
  const char *env = getenv("WOWLAN_INPUT_DIR");
  return (env && env[0]) ? env : INPUT_DIR;
}

static volatile sig_atomic_t g_running = 1;
static void sig_handler(int sig) {
  (void)sig;
  g_running = 0;
}

static int is_human_input_device(int fd) {
  char name[128] = {0};
  if (ioctl(fd, EVIOCGNAME(sizeof(name) - 1), name) >= 0) {
    if (strstr(name, "Power Button") || strstr(name, "Sleep Button") ||
        strstr(name, "Lid Switch") || strstr(name, "Video Bus") ||
        strstr(name, "PC Speaker") || strstr(name, "Wireless hotkeys") ||
        strstr(name, "HP WMI") || strstr(name, "HD-Audio")) {
      return 0;
    }
  }

  unsigned long ev_bits[NBITS(EV_MAX)] = {0};
  if (ioctl(fd, EVIOCGBIT(0, sizeof(ev_bits)), ev_bits) < 0)
    return 0;

  if (test_bit(EV_KEY, ev_bits)) {
    unsigned long key_bits[NBITS(KEY_MAX)] = {0};
    if (ioctl(fd, EVIOCGBIT(EV_KEY, sizeof(key_bits)), key_bits) >= 0) {
      if (test_bit(KEY_ENTER, key_bits) || test_bit(KEY_SPACE, key_bits) ||
          test_bit(KEY_A, key_bits) || test_bit(BTN_LEFT, key_bits) ||
          test_bit(BTN_TOUCH, key_bits)) {
        return 1;
      }
    }
  }
  if (test_bit(EV_REL, ev_bits)) {
    unsigned long rel_bits[NBITS(REL_MAX)] = {0};
    if (ioctl(fd, EVIOCGBIT(EV_REL, sizeof(rel_bits)), rel_bits) >= 0) {
      if (test_bit(REL_X, rel_bits) || test_bit(REL_Y, rel_bits)) {
        return 1;
      }
    }
  }
  if (test_bit(EV_ABS, ev_bits)) {
    unsigned long abs_bits[NBITS(ABS_MAX)] = {0};
    if (ioctl(fd, EVIOCGBIT(EV_ABS, sizeof(abs_bits)), abs_bits) >= 0) {
      if (test_bit(ABS_X, abs_bits) || test_bit(ABS_MT_POSITION_X, abs_bits)) {
        return 1;
      }
    }
  }
  return 0;
}

static void add_input_device(int epoll_fd, const char *path) {
  int fd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC);
  if (fd < 0)
    return;

  if (!is_human_input_device(fd)) {
    close(fd);
    return;
  }

  // Drain any stale events in the buffer at open time
  struct input_event junk[32];
  while (read(fd, junk, sizeof(junk)) > 0) {
  }

  struct epoll_event ev;
  memset(&ev, 0, sizeof(ev));
  ev.events = EPOLLIN | EPOLLRDHUP | EPOLLHUP | EPOLLERR;
  ev.data.fd = fd;
  if (epoll_ctl(epoll_fd, EPOLL_CTL_ADD, fd, &ev) < 0) {
    close(fd);
  }
}

static void scan_initial_input_devices(int epoll_fd) {
  const char *input_dir = get_input_dir();
  DIR *dir = opendir(input_dir);
  if (!dir)
    return;
  struct dirent *ent;
  while ((ent = readdir(dir)) != NULL) {
    if (strncmp(ent->d_name, "event", 5) == 0) {
      char path[512];
      snprintf(path, sizeof(path), "%s/%s", input_dir, ent->d_name);
      add_input_device(epoll_fd, path);
    }
  }
  closedir(dir);
}

static int handle_inotify_events(int epoll_fd, int inotify_fd) {
  const char *input_dir = get_input_dir();
  char buf[4096] __attribute__((aligned(__alignof__(struct inotify_event))));
  ssize_t len = read(inotify_fd, buf, sizeof(buf));
  if (len <= 0)
    return 0;

  const struct inotify_event *ie;
  for (char *ptr = buf; ptr < buf + len;
       ptr += sizeof(struct inotify_event) + ie->len) {
    ie = (const struct inotify_event *)ptr;
    if (ie->len > 0 && strncmp(ie->name, "event", 5) == 0) {
      char path[512];
      snprintf(path, sizeof(path), "%s/%s", input_dir, ie->name);
      add_input_device(epoll_fd, path);
    }
  }
  return 0;
}

static int check_human_activity(int dev_fd) {
  struct input_event ie[32];
  ssize_t rb = read(dev_fd, ie, sizeof(ie));
  if (rb < (ssize_t)sizeof(struct input_event))
    return 0;

  size_t count = (size_t)rb / sizeof(struct input_event);
  for (size_t i = 0; i < count; i++) {
    // Human interaction: any key/button press (including BTN_TOUCH=1 on
    // touchpad) or relative mouse movement/scroll.
    if ((ie[i].type == EV_KEY && ie[i].value == 1) ||
        (ie[i].type == EV_REL && (ie[i].code == REL_X || ie[i].code == REL_Y ||
                                  ie[i].code == REL_WHEEL))) {
      return 1;
    }
  }
  return 0;
}

struct nl_watch_ctx {
  uint32_t target_ifindex;
  int disconnected;
};

static int nl_event_cb(struct nl_msg *msg, void *arg) {
  struct nl_watch_ctx *ctx = (struct nl_watch_ctx *)arg;
  struct nlmsghdr *nlh = nlmsg_hdr(msg);
  if (!genlmsg_valid_hdr(nlh, 0))
    return NL_SKIP;
  struct genlmsghdr *gnlh = nlmsg_data(nlh);
  struct nlattr *tb[NL80211_ATTR_MAX + 1];

  if (nla_parse(tb, NL80211_ATTR_MAX, genlmsg_attrdata(gnlh, 0),
                genlmsg_attrlen(gnlh, 0), NULL) < 0) {
    return NL_SKIP;
  }

  uint32_t ifindex = 0;
  if (tb[NL80211_ATTR_IFINDEX]) {
    ifindex = nla_get_u32(tb[NL80211_ATTR_IFINDEX]);
  }

  if (ctx->target_ifindex != 0 && ifindex != 0 &&
      ctx->target_ifindex != ifindex) {
    return NL_SKIP;
  }

  switch (gnlh->cmd) {
  case NL80211_CMD_DISCONNECT:
  case NL80211_CMD_DEAUTHENTICATE:
  case NL80211_CMD_DISASSOCIATE:
    ctx->disconnected = 1;
    break;
  default:
    break;
  }
  return NL_SKIP;
}

static void match_kmsg_line(const char *line, char *last_matched, size_t cap) {
  if (strstr(line, "PM: suspend entry") ||
      strstr(line, "PM: suspend-to-idle") ||
      strstr(line, "Suspending console")) {
    snprintf(last_matched, cap, "unknown");
  }
  if (strstr(line, "WOW: Rx deauth") || strstr(line, "WOW: AP is off")) {
    snprintf(last_matched, cap, "wifi-disc");
  } else if (strstr(line, "Rx NLO")) {
    snprintf(last_matched, cap, "wifi-nd");
  } else if (strstr(line, "WOW: Rx magic packet")) {
    snprintf(last_matched, cap, "wifi-magic");
  } else {
    const char *unk = strstr(line, "Unknown wakeup reason ");
    if (unk) {
      const char *val = unk + strlen("Unknown wakeup reason ");
      if (val[0] == '0' && (val[1] == '\0' || val[1] == '\n' ||
                            val[1] == '\r' || val[1] == ' ')) {
        snprintf(last_matched, cap, "user");
      }
    }
  }
}

static int cmd_wake_reason(void) {
  char last_matched[32] = "unknown";
  int fd = open("/dev/kmsg", O_RDONLY | O_NONBLOCK);
  if (fd >= 0) {
    char buf[2048];
    int epipe_retries = 0;
    while (1) {
      ssize_t n = read(fd, buf, sizeof(buf) - 1);
      if (n > 0) {
        buf[n] = '\0';
        match_kmsg_line(buf, last_matched, sizeof(last_matched));
      } else if (n < 0 && errno == EINTR) {
        continue;
      } else if (n < 0 && errno == EPIPE && epipe_retries++ < 16) {
        continue;
      } else {
        break;
      }
    }
    close(fd);
    printf("%s\n", last_matched);
    return 0;
  }

  FILE *p = popen("journalctl -k -b 0 -n 60 -o cat 2>/dev/null", "r");
  if (p) {
    char line[512];
    while (fgets(line, sizeof(line), p)) {
      match_kmsg_line(line, last_matched, sizeof(last_matched));
    }
    pclose(p);
    printf("%s\n", last_matched);
    return 0;
  }

  printf("unknown\n");
  return 0;
}

static int cmd_wait_input(int timeout_sec) {
  signal(SIGINT, sig_handler);
  signal(SIGTERM, sig_handler);

  int epoll_fd = epoll_create1(EPOLL_CLOEXEC);
  if (epoll_fd < 0)
    return 1;

  int inotify_fd = inotify_init1(IN_NONBLOCK | IN_CLOEXEC);
  if (inotify_fd >= 0) {
    inotify_add_watch(inotify_fd, get_input_dir(), IN_CREATE | IN_ATTRIB);
    struct epoll_event ev;
    memset(&ev, 0, sizeof(ev));
    ev.events = EPOLLIN;
    ev.data.fd = inotify_fd;
    epoll_ctl(epoll_fd, EPOLL_CTL_ADD, inotify_fd, &ev);
  }

  scan_initial_input_devices(epoll_fd);

  struct epoll_event events[MAX_EPOLL_EVENTS];
  long timeout_ms = -1;
  if (timeout_sec == 0) {
    timeout_ms = 0;
  } else if (timeout_sec > 0) {
    long max_sec = INT_MAX / 1000;
    long clamped = (timeout_sec > max_sec) ? max_sec : timeout_sec;
    timeout_ms = clamped * 1000L;
  }
  long remaining_ms = timeout_ms;
  struct timespec start_ts, now_ts;
  clock_gettime(CLOCK_MONOTONIC, &start_ts);

  while (g_running) {
    int wait_ms = (remaining_ms < 0) ? -1
                  : (remaining_ms > INT_MAX) ? INT_MAX
                                             : (int)remaining_ms;
    int nfds = epoll_wait(epoll_fd, events, MAX_EPOLL_EVENTS, wait_ms);

    if (nfds < 0) {
      if (errno == EINTR)
        continue;
      break;
    }

    if (nfds == 0) {
      printf("timeout\n");
      close(epoll_fd);
      if (inotify_fd >= 0)
        close(inotify_fd);
      return 1;
    }

    for (int i = 0; i < nfds; i++) {
      if (events[i].data.fd == inotify_fd) {
        handle_inotify_events(epoll_fd, inotify_fd);
      } else {
        int dev_fd = events[i].data.fd;
        if (events[i].events & (EPOLLHUP | EPOLLRDHUP | EPOLLERR)) {
          epoll_ctl(epoll_fd, EPOLL_CTL_DEL, dev_fd, NULL);
          close(dev_fd);
          continue;
        }
        if (check_human_activity(dev_fd)) {
          printf("user_input\n");
          close(epoll_fd);
          if (inotify_fd >= 0)
            close(inotify_fd);
          return 0;
        }
      }
    }

    if (timeout_ms >= 0) {
      clock_gettime(CLOCK_MONOTONIC, &now_ts);
      long elapsed_ms = (now_ts.tv_sec - start_ts.tv_sec) * 1000L +
                        (now_ts.tv_nsec - start_ts.tv_nsec) / 1000000L;
      remaining_ms = timeout_ms - elapsed_ms;
      if (remaining_ms <= 0) {
        printf("timeout\n");
        close(epoll_fd);
        if (inotify_fd >= 0)
          close(inotify_fd);
        return 1;
      }
    }
  }

  close(epoll_fd);
  if (inotify_fd >= 0)
    close(inotify_fd);
  return 1;
}

static int is_iface_carrier_down(const char *ifname) {
  char path[128];
  snprintf(path, sizeof(path), "/sys/class/net/%s/carrier", ifname);
  FILE *f = fopen(path, "r");
  if (!f)
    return 1;
  char val = '0';
  int n = fread(&val, 1, 1, f);
  fclose(f);
  if (n < 1 || val == '0')
    return 1;

  snprintf(path, sizeof(path), "/sys/class/net/%s/operstate", ifname);
  f = fopen(path, "r");
  if (!f)
    return 1;
  char state[32] = {0};
  if (fgets(state, sizeof(state), f)) {
    if (strstr(state, "down") || strstr(state, "dormant")) {
      fclose(f);
      return 1;
    }
  }
  fclose(f);
  return 0;
}

static int cmd_wait_disc(const char *ifname, int timeout_sec) {
  if (!ifname || !ifname[0] || strchr(ifname, '/') || strstr(ifname, "..")) {
    fprintf(stderr, "Invalid interface name\n");
    return 1;
  }

  if (timeout_sec == 0) {
    if (is_iface_carrier_down(ifname)) {
      printf("disconnected\n");
      return 0;
    }
    printf("timeout\n");
    return 1;
  }

  signal(SIGINT, sig_handler);
  signal(SIGTERM, sig_handler);

  struct nl_watch_ctx ctx;
  memset(&ctx, 0, sizeof(ctx));
  ctx.target_ifindex = if_nametoindex(ifname);

  struct nl_sock *nl_sock = nl_socket_alloc();
  int nl_fd = -1;
  if (nl_sock) {
    if (genl_connect(nl_sock) == 0) {
      int mcgrp = genl_ctrl_resolve_grp(nl_sock, "nl80211", "mlme");
      if (mcgrp >= 0 && nl_socket_add_membership(nl_sock, mcgrp) == 0) {
        nl_socket_disable_seq_check(nl_sock);
        nl_socket_set_nonblocking(nl_sock);
        nl_socket_modify_cb(nl_sock, NL_CB_VALID, NL_CB_CUSTOM, nl_event_cb,
                            &ctx);
        nl_fd = nl_socket_get_fd(nl_sock);
      }
    }
  }

  int epoll_fd = epoll_create1(EPOLL_CLOEXEC);
  if (epoll_fd < 0) {
    if (nl_sock)
      nl_socket_free(nl_sock);
    return 1;
  }

  int inotify_fd = inotify_init1(IN_NONBLOCK | IN_CLOEXEC);
  if (inotify_fd >= 0) {
    inotify_add_watch(inotify_fd, get_input_dir(), IN_CREATE | IN_ATTRIB);
    struct epoll_event ev;
    memset(&ev, 0, sizeof(ev));
    ev.events = EPOLLIN;
    ev.data.fd = inotify_fd;
    epoll_ctl(epoll_fd, EPOLL_CTL_ADD, inotify_fd, &ev);
  }

  scan_initial_input_devices(epoll_fd);

  if (nl_fd >= 0) {
    struct epoll_event ev;
    memset(&ev, 0, sizeof(ev));
    ev.events = EPOLLIN;
    ev.data.fd = nl_fd;
    epoll_ctl(epoll_fd, EPOLL_CTL_ADD, nl_fd, &ev);
  }

  struct epoll_event events[MAX_EPOLL_EVENTS];
  long timeout_ms = -1;
  if (timeout_sec > 0) {
    long max_sec = INT_MAX / 1000;
    long clamped = (timeout_sec > max_sec) ? max_sec : timeout_sec;
    timeout_ms = clamped * 1000L;
  }
  struct timespec start_ts, now_ts;
  clock_gettime(CLOCK_MONOTONIC, &start_ts);

  int exit_code = 1;
  const long carrier_grace_ms = 2000;

  while (g_running) {
    clock_gettime(CLOCK_MONOTONIC, &now_ts);
    long elapsed_ms = (now_ts.tv_sec - start_ts.tv_sec) * 1000L +
                      (now_ts.tv_nsec - start_ts.tv_nsec) / 1000000L;

    if (elapsed_ms >= carrier_grace_ms) {
      if (is_iface_carrier_down(ifname)) {
        printf("disconnected\n");
        exit_code = 0;
        goto finish;
      }
    }

    if (timeout_ms >= 0 && elapsed_ms >= timeout_ms) {
      printf("timeout\n");
      exit_code = 1;
      break;
    }

    long wait_ms;
    if (elapsed_ms < carrier_grace_ms) {
      wait_ms = carrier_grace_ms - elapsed_ms;
      if (timeout_ms >= 0 && (elapsed_ms + wait_ms) > timeout_ms) {
        wait_ms = timeout_ms - elapsed_ms;
      }
    } else {
      wait_ms = (timeout_ms >= 0) ? (timeout_ms - elapsed_ms) : 1000L;
      if (wait_ms > 1000L) {
        wait_ms = 1000L;
      }
    }

    int nfds = epoll_wait(epoll_fd, events, MAX_EPOLL_EVENTS,
                          (wait_ms > 0) ? (int)wait_ms : 0);

    if (nfds < 0) {
      if (errno == EINTR)
        continue;
      break;
    }

    for (int i = 0; i < nfds; i++) {
      if (events[i].data.fd == inotify_fd) {
        handle_inotify_events(epoll_fd, inotify_fd);
      } else if (events[i].data.fd == nl_fd) {
        nl_recvmsgs_default(nl_sock);
        if (ctx.disconnected) {
          printf("disconnected\n");
          exit_code = 0;
          goto finish;
        }
      } else {
        int dev_fd = events[i].data.fd;
        if (events[i].events & (EPOLLHUP | EPOLLRDHUP | EPOLLERR)) {
          epoll_ctl(epoll_fd, EPOLL_CTL_DEL, dev_fd, NULL);
          close(dev_fd);
          continue;
        }
        if (check_human_activity(dev_fd)) {
          printf("user_input\n");
          exit_code = 2;
          goto finish;
        }
      }
    }
  }

finish:
  close(epoll_fd);
  if (inotify_fd >= 0)
    close(inotify_fd);
  if (nl_sock)
    nl_socket_free(nl_sock);
  return exit_code;
}

static int parse_nonneg_int(const char *s, int *out) {
  if (!s || !s[0])
    return -1;
  errno = 0;
  char *end = NULL;
  long v = strtol(s, &end, 10);
  if (errno != 0 || !end || *end != '\0' || v < 0 || v > INT_MAX)
    return -1;
  *out = (int)v;
  return 0;
}

static void print_usage(FILE *stream, const char *prog) {
  fprintf(stream,
          "Usage:\n"
          "  %s wake-reason\n"
          "  %s wait-input [timeout_sec]\n"
          "  %s wait-disc <iface> [timeout_sec]\n",
          prog, prog, prog);
}

int main(int argc, char **argv) {
  if (argc < 2) {
    print_usage(stderr, argv[0]);
    return 1;
  }

  if (strcmp(argv[1], "-h") == 0 || strcmp(argv[1], "--help") == 0) {
    print_usage(stdout, argv[0]);
    return 0;
  }

  if (strcmp(argv[1], "wake-reason") == 0) {
    return cmd_wake_reason();
  } else if (strcmp(argv[1], "wait-input") == 0) {
    int timeout = -1;
    if (argc >= 3 && parse_nonneg_int(argv[2], &timeout) < 0) {
      fprintf(stderr, "Invalid timeout: %s\n", argv[2]);
      return 1;
    }
    return cmd_wait_input(timeout);
  } else if (strcmp(argv[1], "wait-disc") == 0) {
    if (argc < 3) {
      fprintf(stderr, "Usage: %s wait-disc <iface> [timeout_sec]\n", argv[0]);
      return 1;
    }
    int timeout = 30;
    if (argc >= 4 && parse_nonneg_int(argv[3], &timeout) < 0) {
      fprintf(stderr, "Invalid timeout: %s\n", argv[3]);
      return 1;
    }
    return cmd_wait_disc(argv[2], timeout);
  }

  fprintf(stderr, "Unknown command: %s\n", argv[1]);
  return 1;
}
