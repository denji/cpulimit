/**
 * cpulimit - limit the CPU usage of a process
 *
 * Copyright (C) 2005-2012 Angelo Marletta
 * Copyright (C) 2016-2017, 2019, 2026 Denys Denysov
 *
 * This program is free software; you can redistribute it and/or
 * modify it under the terms of the GNU General Public License
 * as published by the Free Software Foundation; either version 2
 * of the License, or (at your option) any later version.
 *
 * This program is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
 * GNU General Public License for more details.
 *
 * You should have received a copy of the GNU General Public License
 * along with this program; if not, write to the Free Software
 * Foundation, Inc., 51 Franklin Street, Fifth Floor, Boston, MA  02110-1301, USA.
 */

#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#include "runtime/lock.h"

#ifndef O_CLOEXEC
#define O_CLOEXEC 0
#endif
#ifndef O_DIRECTORY
#define O_DIRECTORY 0
#endif
#ifndef O_NOFOLLOW
#define O_NOFOLLOW 0
#endif

/*
 * A directory is acceptable when it is a directory, ours, and not writable by group or others:
 * another user must not be able to substitute a lock file. The test is made on an open
 * descriptor, so what was checked is what is used.
 */
static int private_dir_ok(int fd) {
    struct stat st;
    if (fstat(fd, &st) != 0 || !S_ISDIR(st.st_mode) || st.st_uid != geteuid()) {
        return 0;
    }
    return (st.st_mode & (S_IWGRP | S_IWOTH)) == 0;
}

/*
 * Open the directory `name` below `parent` (a descriptor, or AT_FDCWD for a path) and return a
 * descriptor for it, creating it with mode 0700 when `create` is set. A symbolic link in its
 * place is not followed. A pre-existing directory that fails private_dir_ok() is refused with
 * EACCES.
 */
static int open_dir_at(int parent, const char *name, int create) {
    int fd;
    if (create && mkdirat(parent, name, 0700) != 0 && errno != EEXIST) {
        return -1;
    }
    fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) {
        if (errno == ELOOP || errno == ENOTDIR) {
            errno = EACCES;
        }
        return -1;
    }
#if !O_CLOEXEC
    (void)fcntl(fd, F_SETFD, FD_CLOEXEC);
#endif
    if (!private_dir_ok(fd)) {
        close(fd);
        errno = EACCES;
        return -1;
    }
    return fd;
}

/*
 * The directory for the lock files, as a descriptor. `rundir` is used as given when it is not
 * NULL. Otherwise $XDG_RUNTIME_DIR/cpulimit, when XDG_RUNTIME_DIR is an absolute path to a
 * directory that is ours and private (it is created by the login system, and is opened here
 * once, without following a symbolic link, so that cpulimit/ is created inside that very
 * directory); else /tmp/cpulimit-<euid>.
 *
 * The environment variable is ignored when the real and effective user differ, so a privileged
 * cpulimit never takes a location from the environment of the user who started it.
 */
static int open_lock_dir(const char *rundir) {
    const char *xdg;
    char tmp[64];
    int n;
    if (rundir != NULL) {
        return open_dir_at(AT_FDCWD, rundir, 1);
    }
    xdg = getuid() == geteuid() ? getenv("XDG_RUNTIME_DIR") : NULL;
    if (xdg != NULL && xdg[0] == '/') {
        int base = open_dir_at(AT_FDCWD, xdg, 0);
        if (base >= 0) {
            int fd = open_dir_at(base, "cpulimit", 1);
            int saved = errno;
            close(base);
            errno = saved;
            return fd;
        }
    }
    n = snprintf(tmp, sizeof(tmp), "/tmp/cpulimit-%lu", (unsigned long)geteuid());
    if (n <= 0 || (size_t)n >= sizeof(tmp)) {
        errno = ENAMETOOLONG;
        return -1;
    }
    return open_dir_at(AT_FDCWD, tmp, 1);
}

enum lock_result target_lock_acquire(pid_t pid, int64_t starttime, const char *rundir, int *fd_out, pid_t *holder) {
    char name[64];
    struct flock fl;
    int dirfd, fd, n;
    dirfd = open_lock_dir(rundir);
    if (dirfd < 0) {
        return LOCK_ERROR;
    }
    n = snprintf(name, sizeof(name), "%ld-%lld.lock", (long)pid, (long long)starttime);
    if (n <= 0 || (size_t)n >= sizeof(name)) {
        close(dirfd);
        errno = ENAMETOOLONG;
        return LOCK_ERROR;
    }
    /* O_NOFOLLOW: never write through a symbolic link, even inside our own directory */
    fd = openat(dirfd, name, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0600);
    {
        int saved = errno;
        close(dirfd);
        errno = saved;
    }
    if (fd < 0) {
        return LOCK_ERROR;
    }
#if !O_CLOEXEC
    (void)fcntl(fd, F_SETFD, FD_CLOEXEC);
#endif
    memset(&fl, 0, sizeof(fl));
    fl.l_type = F_WRLCK;
    fl.l_whence = SEEK_SET;
    fl.l_start = 0;
    fl.l_len = 0;
    if (fcntl(fd, F_SETLK, &fl) == 0) {
        *fd_out = fd;
        return LOCK_ACQUIRED;
    }
    if (errno == EACCES || errno == EAGAIN) {
        if (holder != NULL) {
            *holder = 0;
            if (fcntl(fd, F_GETLK, &fl) == 0 && fl.l_type != F_UNLCK) {
                *holder = fl.l_pid;
            }
        }
        close(fd);
        return LOCK_BUSY;
    }
    {
        int saved = errno;
        close(fd);
        errno = saved;
    }
    return LOCK_ERROR;
}

void target_lock_release(int fd) {
    if (fd >= 0) {
        close(fd); /* closing the descriptor releases the record lock */
    }
}
