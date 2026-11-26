// SPDX-License-Identifier: MIT
// Copyright (C) 2026 unkernel contributors
/* Signals on a kernel on kwemu: handlers and rt_sigreturn, SA_SIGINFO, masks and pending, SA_RESTART against
 * EINTR, sigsuspend, SIGCHLD, SA_RESETHAND, default actions, and the FP/SIMD registers across a handler. */
#include <errno.h>
#include <signal.h>
#include <stdio.h>
#include <string.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

static int bad;
#define CHECK(c) do { if (!(c)) { printf("FAIL line %d: %s (errno %d)\n", __LINE__, #c, errno); bad++; } } while (0)

static volatile sig_atomic_t hits, last_sig, info_signo, chld;
static volatile double fp_in_handler;

static void on_usr1(int sig) {
    hits++;
    last_sig = sig;
    /* Clobber the FP registers: the interrupted code's values must come back from the frame. */
    volatile double x = 3.0;
    fp_in_handler = x * x * x;
}
static void on_info(int sig, siginfo_t *si, void *uc) {
    (void)uc;
    info_signo = si->si_signo;
    hits += sig == SIGUSR2;
}
static void on_chld(int sig) { (void)sig; chld++; }

static void set(int sig, void (*h)(int), int flags) {
    struct sigaction sa;
    memset(&sa, 0, sizeof sa);
    sa.sa_handler = h;
    sa.sa_flags = flags;
    sigemptyset(&sa.sa_mask);
    CHECK(sigaction(sig, &sa, 0) == 0);
}

/* A child that sends `sig` to its parent after `ms`, then exits. */
static pid_t poke_later(int sig, int ms) {
    pid_t parent = getpid(), c = fork();
    if (c == 0) {
        struct timespec t = {0, ms * 1000000L};
        nanosleep(&t, 0);
        kill(parent, sig);
        _exit(0);
    }
    return c;
}

int main(void) {
    int st;

    /* A handler runs and returns to where the program was. */
    set(SIGUSR1, on_usr1, 0);
    volatile double keep = 1.5;
    CHECK(kill(getpid(), SIGUSR1) == 0);
    CHECK(hits == 1 && last_sig == SIGUSR1);
    CHECK(keep * 2 == 3.0 && fp_in_handler == 27.0);

    /* SA_SIGINFO: siginfo's signal number. */
    struct sigaction sa;
    memset(&sa, 0, sizeof sa);
    sa.sa_sigaction = on_info;
    sa.sa_flags = SA_SIGINFO;
    CHECK(sigaction(SIGUSR2, &sa, 0) == 0);
    raise(SIGUSR2);
    CHECK(info_signo == SIGUSR2 && hits == 2);

    /* Blocked: pends, shows in sigpending, runs on unblock. */
    sigset_t m, old, pend;
    sigemptyset(&m);
    sigaddset(&m, SIGUSR1);
    CHECK(sigprocmask(SIG_BLOCK, &m, &old) == 0);
    raise(SIGUSR1);
    CHECK(hits == 2);
    CHECK(sigpending(&pend) == 0 && sigismember(&pend, SIGUSR1));
    CHECK(sigprocmask(SIG_SETMASK, &old, 0) == 0);
    CHECK(hits == 3);

    /* Ignored: nothing happens. */
    signal(SIGUSR2, SIG_IGN);
    raise(SIGUSR2);
    CHECK(hits == 3);

    /* A blocking read interrupted: EINTR without SA_RESTART ... */
    int p[2];
    CHECK(pipe(p) == 0);
    char b;
    pid_t c = poke_later(SIGUSR1, 20);
    errno = 0;
    CHECK(read(p[0], &b, 1) == -1 && errno == EINTR);
    CHECK(hits == 4);
    waitpid(c, &st, 0);

    /* ... and restarted with it (the child writes after the signal, so the read completes). */
    set(SIGUSR1, on_usr1, SA_RESTART);
    pid_t parent = getpid();
    c = fork();
    if (c == 0) {
        struct timespec t = {0, 20000000L};
        nanosleep(&t, 0);
        kill(parent, SIGUSR1);
        nanosleep(&t, 0);
        write(p[1], "x", 1);
        _exit(0);
    }
    CHECK(read(p[0], &b, 1) == 1 && b == 'x');
    CHECK(hits == 5);
    waitpid(c, &st, 0);

    /* nanosleep is never restarted. */
    c = poke_later(SIGUSR1, 20);
    struct timespec ten = {10, 0};
    errno = 0;
    CHECK(nanosleep(&ten, 0) == -1 && errno == EINTR);
    CHECK(hits == 6);
    waitpid(c, &st, 0);

    /* sigsuspend: waits with SIGUSR1 unblocked, returns EINTR, the old mask (SIGUSR1 blocked) is back. */
    CHECK(sigprocmask(SIG_BLOCK, &m, &old) == 0);
    c = poke_later(SIGUSR1, 20);
    sigset_t none;
    sigemptyset(&none);
    errno = 0;
    CHECK(sigsuspend(&none) == -1 && errno == EINTR);
    CHECK(hits == 7);
    sigset_t now;
    CHECK(sigprocmask(SIG_SETMASK, 0, &now) == 0 && sigismember(&now, SIGUSR1));
    CHECK(sigprocmask(SIG_SETMASK, &old, 0) == 0);
    waitpid(c, &st, 0);

    /* SIGCHLD reaches a handler; by default it is ignored. */
    set(SIGCHLD, on_chld, SA_RESTART);
    c = fork();
    if (c == 0) _exit(3);
    CHECK(waitpid(c, &st, 0) == c && WIFEXITED(st) && WEXITSTATUS(st) == 3);
    CHECK(chld == 1);

    /* SA_RESETHAND: the first delivery resets the action, so the second is the default (fatal, in a child). */
    c = fork();
    if (c == 0) {
        set(SIGUSR1, on_usr1, SA_RESETHAND);
        raise(SIGUSR1);
        raise(SIGUSR1);
        _exit(0);
    }
    CHECK(waitpid(c, &st, 0) == c && WIFSIGNALED(st) && WTERMSIG(st) == SIGUSR1);

    /* Default actions: SIGTERM ends a blocked child, SIGKILL cannot be caught or blocked. */
    c = fork();
    if (c == 0) {
        pause();
        _exit(0);
    }
    kill(c, SIGTERM);
    CHECK(waitpid(c, &st, 0) == c && WIFSIGNALED(st) && WTERMSIG(st) == SIGTERM);
    c = fork();
    if (c == 0) {
        sigset_t all;
        sigfillset(&all);
        sigprocmask(SIG_BLOCK, &all, 0);
        for (;;) pause();
    }
    kill(c, SIGKILL);
    CHECK(waitpid(c, &st, 0) == c && WIFSIGNALED(st) && WTERMSIG(st) == SIGKILL);
    CHECK(sigaction(SIGKILL, &sa, 0) == -1 && errno == EINVAL);

    printf(bad ? "sigtest: %d failures\n" : "sigtest ok\n", bad);
    return bad ? 1 : 7;
}
