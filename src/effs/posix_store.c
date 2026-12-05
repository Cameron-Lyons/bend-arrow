// POSIX Store Effects
// ===================
// Portable Linux & macOS durability and locking primitives for src/posix_store.bend:
//   - fsync(file)
//   - fsync_dir(dir_path)
//   - rename(from, to)
//   - unlink(path)
//   - flock(file, op)   // op: 0 = LOCK_SH, 1 = LOCK_EX, 2 = LOCK_UN

#ifndef BEND_ARROW_POSIX_STORE_EFFS
#define BEND_ARROW_POSIX_STORE_EFFS

#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <unistd.h>

static bool posix_store_path(Env e, Term t, char** out, u64* n) {
  *out = io_cstr(e, t, n);
  if (*out == NULL || io_nul(*out, *n)) {
    if (*out != NULL) {
      free(*out);
    }
    *out = NULL;
    return false;
  }
  return true;
}

static Term posix_store_unit_done(Env e) {
  return io_done(e, term_pak(CID(Unit), 0));
}

static Term posix_store_unit_pack(Env e, IoWork* w) {
  return w->code != 0 ? io_fail(e, w->code, NULL) : posix_store_unit_done(e);
}

#endif

#ifdef CID(fsync)

static void posix_store_fsync_call(IoWork* w) {
  int r;
  do {
    r = fsync((int)w->hand);
  } while (r < 0 && errno == EINTR);
  io_sys_end(w, r);
}

static Term posix_store_fsync_pack(Env e, IoWork* w) {
  Term r = w->code != 0 ? io_fail(e, w->code, NULL) : posix_store_unit_done(e);
  return io_tup(e, io_hand(w->hand), r);
}

Term posix_store_fsync_run(Env e, Term* f, IoWork* w) {
  w->hand = (intptr_t)io_hand_v(f[0]);
  w->code = 0;
  return io_work(w, posix_store_fsync_call, posix_store_fsync_pack);
}

static void __attribute__((constructor)) posix_store_fsync_use(void) {
  io_eff(CID(fsync), posix_store_fsync_run);
}

#endif

#ifdef CID(fsync_dir)

static void posix_store_fsync_dir_call(IoWork* w) {
  int fd;
  do {
    fd = open(w->data, O_RDONLY
#ifdef O_DIRECTORY
      | O_DIRECTORY
#endif
    );
  } while (fd < 0 && errno == EINTR);
  if (fd < 0) {
    io_sys_end(w, -1);
    return;
  }
  int r;
  do {
    r = fsync(fd);
  } while (r < 0 && errno == EINTR);
  int saved = r < 0 ? errno : 0;
  int cr;
  do {
    cr = close(fd);
  } while (cr < 0 && errno == EINTR);
  // Some special filesystems return EINVAL for fsync on a directory fd.
  if (saved != 0 && saved != EINVAL) {
    w->code = saved;
  } else if (cr < 0 && saved == 0) {
    w->code = errno;
  } else {
    w->code = 0;
  }
}

static Term posix_store_fsync_dir_pack(Env e, IoWork* w) {
  free(w->data);
  return posix_store_unit_pack(e, w);
}

Term posix_store_fsync_dir_run(Env e, Term* f, IoWork* w) {
  if (!posix_store_path(e, f[0], &w->data, &w->size)) {
    return io_fail(e, EINVAL, NULL);
  }
  w->code = 0;
  return io_work(w, posix_store_fsync_dir_call, posix_store_fsync_dir_pack);
}

static void __attribute__((constructor)) posix_store_fsync_dir_use(void) {
  io_eff(CID(fsync_dir), posix_store_fsync_dir_run);
}

#endif

#ifdef CID(rename)

static void posix_store_rename_call(IoWork* w) {
  io_sys_end(w, rename(w->data, w->text));
}

static Term posix_store_rename_pack(Env e, IoWork* w) {
  free(w->data);
  free(w->text);
  return posix_store_unit_pack(e, w);
}

Term posix_store_rename_run(Env e, Term* f, IoWork* w) {
  u64 to_len = 0;
  w->data = NULL;
  w->text = NULL;
  if (!posix_store_path(e, f[0], &w->data, &w->size)
    || !posix_store_path(e, f[1], &w->text, &to_len)) {
    free(w->data);
    free(w->text);
    w->data = NULL;
    w->text = NULL;
    return io_fail(e, EINVAL, NULL);
  }
  w->code = 0;
  return io_work(w, posix_store_rename_call, posix_store_rename_pack);
}

static void __attribute__((constructor)) posix_store_rename_use(void) {
  io_eff(CID(rename), posix_store_rename_run);
}

#endif

#ifdef CID(unlink)

static void posix_store_unlink_call(IoWork* w) {
  io_sys_end(w, unlink(w->data));
}

static Term posix_store_unlink_pack(Env e, IoWork* w) {
  free(w->data);
  return posix_store_unit_pack(e, w);
}

Term posix_store_unlink_run(Env e, Term* f, IoWork* w) {
  if (!posix_store_path(e, f[0], &w->data, &w->size)) {
    return io_fail(e, EINVAL, NULL);
  }
  w->code = 0;
  return io_work(w, posix_store_unlink_call, posix_store_unlink_pack);
}

static void __attribute__((constructor)) posix_store_unlink_use(void) {
  io_eff(CID(unlink), posix_store_unlink_run);
}

#endif

#ifdef CID(flock_raw)

static int posix_store_flock_op(u32 op) {
  if (op == 0) {
    return LOCK_SH | LOCK_NB;
  }
  if (op == 1) {
    return LOCK_EX | LOCK_NB;
  }
  if (op == 2) {
    return LOCK_UN;
  }
  return -1;
}

static Term posix_store_flock_try(Env e, IoWork* w) {
  int fd = (int)w->hand;
  int flags = (int)w->made;
  int r;
  do {
    r = flock(fd, flags);
  } while (r < 0 && errno == EINTR);
  if (r == 0) {
    return io_tup(e, io_hand(w->hand), posix_store_unit_done(e));
  }
  int err = errno;
  if ((err == EWOULDBLOCK || err == EAGAIN) && (flags & LOCK_NB)) {
    // Non-blocking retry on timer so concurrent IO.fork fibers and OS processes
    // never stall the event loop or worker thread pool.
    return io_wait_on(w, 0, 0, io_tick() + 1000000ull, posix_store_flock_try);
  }
  return io_tup(e, io_hand(w->hand), io_fail(e, err, NULL));
}

Term posix_store_flock_run(Env e, Term* f, IoWork* w) {
  w->hand = (intptr_t)io_hand_v(f[0]);
  int flags = posix_store_flock_op((u32)f[1]);
  if (flags < 0) {
    return io_tup(e, io_hand(w->hand), io_fail(e, EINVAL, NULL));
  }
  w->made = (intptr_t)flags;
  return posix_store_flock_try(e, w);
}

static void __attribute__((constructor)) posix_store_flock_use(void) {
  io_eff(CID(flock_raw), posix_store_flock_run);
}

#endif
