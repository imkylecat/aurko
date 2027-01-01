// Writes the sandbox's system call filter to standard output, for bwrap --seccomp.
// It follows Flatpak's blocklist, plus newer calls with a history of kernel bugs.
//
//   seccomp strict   for native programs
//   seccomp proton   also allows what Proton and the Steam Linux Runtime need:
//                    nested namespaces and mounts, ptrace and 32-bit code

#define _GNU_SOURCE
#include <errno.h>
#include <sched.h>
#include <seccomp.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/resource.h>
#include <sys/socket.h>
#include <unistd.h>

#ifndef CLONE_NEWTIME
#define CLONE_NEWTIME 0x00000080
#endif

static scmp_filter_ctx ctx;

static void check(int result, const char *what) {
  if (result < 0) {
    fprintf(stderr, "seccomp: %s: %s\n", what, strerror(-result));
    exit(1);
  }
}

static void deny(const char *name, int error) {
  int call = seccomp_syscall_resolve_name(name);
  if (call == __NR_SCMP_ERROR) {
    fprintf(stderr, "seccomp: unknown system call %s\n", name);
    exit(1);
  }
  int result = seccomp_rule_add(ctx, SCMP_ACT_ERRNO(error), call, 0);
  check(result == -EDOM ? 0 : result, name); // not every call exists on 32-bit
}

int main(int argc, char **argv) {
  if (argc != 2 || (strcmp(argv[1], "strict") && strcmp(argv[1], "proton"))) {
    fprintf(stderr, "usage: seccomp strict|proton\n");
    return 1;
  }
  int proton = !strcmp(argv[1], "proton");

  ctx = seccomp_init(SCMP_ACT_ALLOW);
  if (!ctx)
    return 1;
  if (proton)
    check(seccomp_arch_add(ctx, SCMP_ARCH_X86), "32-bit support");

  static const char *const always[] = {
      // kernel and system administration
      "acct", "add_key", "bpf", "delete_module", "fanotify_init", "finit_module", "init_module",
      "kexec_file_load", "kexec_load", "keyctl", "lookup_dcookie", "name_to_handle_at",
      "open_by_handle_at", "perf_event_open", "quotactl", "quotactl_fd", "reboot", "request_key",
      "swapoff", "swapon", "syslog", "uselib", "vhangup",
      // large and often exploited
      "io_uring_enter", "io_uring_register", "io_uring_setup", "userfaultfd",
      // memory placement
      "mbind", "migrate_pages", "move_pages", "set_mempolicy", "set_mempolicy_home_node",
  };
  for (size_t i = 0; i < sizeof always / sizeof *always; i++)
    deny(always[i], EPERM);

  // typing into the terminal that started the program
  check(seccomp_rule_add(ctx, SCMP_ACT_ERRNO(EPERM), SCMP_SYS(ioctl), 1,
                         SCMP_A1(SCMP_CMP_MASKED_EQ, 0xFFFFFFFFu, (scmp_datum_t)TIOCSTI)), "TIOCSTI");
  check(seccomp_rule_add(ctx, SCMP_ACT_ERRNO(EPERM), SCMP_SYS(ioctl), 1,
                         SCMP_A1(SCMP_CMP_MASKED_EQ, 0xFFFFFFFFu, (scmp_datum_t)TIOCLINUX)), "TIOCLINUX");

  // a core size other than 1 byte would hand crashes to the system's crash handler, so
  // pretend to change it
  check(seccomp_rule_add(ctx, SCMP_ACT_ERRNO(0), SCMP_SYS(setrlimit), 1,
                         SCMP_A0(SCMP_CMP_EQ, RLIMIT_CORE)), "setrlimit");
  check(seccomp_rule_add(ctx, SCMP_ACT_ERRNO(0), SCMP_SYS(prlimit64), 2,
                         SCMP_A1(SCMP_CMP_EQ, RLIMIT_CORE), SCMP_A2(SCMP_CMP_NE, 0)), "prlimit64");

  // every socket family but local, IPv4, IPv6 and netlink
  for (int family = 0; family < AF_MAX; family++)
    if (family != AF_UNIX && family != AF_INET && family != AF_INET6 && family != AF_NETLINK)
      check(seccomp_rule_add(ctx, SCMP_ACT_ERRNO(EAFNOSUPPORT), SCMP_SYS(socket), 1,
                             SCMP_A0(SCMP_CMP_EQ, (scmp_datum_t)family)), "socket");
  check(seccomp_rule_add(ctx, SCMP_ACT_ERRNO(EAFNOSUPPORT), SCMP_SYS(socket), 1,
                         SCMP_A0(SCMP_CMP_GE, AF_MAX)), "socket");

  if (!proton) {
    static const char *const strict[] = {
        "chroot", "fsconfig", "fsmount", "fsopen", "fspick", "kcmp", "modify_ldt", "mount",
        "mount_setattr", "move_mount", "open_tree", "pidfd_getfd", "pivot_root", "process_vm_readv",
        "process_vm_writev", "ptrace", "setns", "umount2", "unshare",
    };
    for (size_t i = 0; i < sizeof strict / sizeof *strict; i++)
      deny(strict[i], EPERM);

    static const unsigned long namespaces[] = {
        CLONE_NEWCGROUP, CLONE_NEWIPC, CLONE_NEWNET, CLONE_NEWNS, CLONE_NEWPID, CLONE_NEWTIME,
        CLONE_NEWUSER, CLONE_NEWUTS,
    };
    for (size_t i = 0; i < sizeof namespaces / sizeof *namespaces; i++)
      if (namespaces[i] > 0xFF) // the low byte is the exit signal
        check(seccomp_rule_add(ctx, SCMP_ACT_ERRNO(EPERM), SCMP_SYS(clone), 1,
                               SCMP_A0(SCMP_CMP_MASKED_EQ, namespaces[i], namespaces[i])), "clone");
    // its flags cannot be inspected, and programs fall back to clone
    deny("clone3", ENOSYS);
  }

  check(seccomp_export_bpf(ctx, STDOUT_FILENO), "export");
  seccomp_release(ctx);
  return 0;
}
