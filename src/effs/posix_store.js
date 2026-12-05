const POSIX_STORE_EPERM = 1;
const POSIX_STORE_EIO = 5;
const POSIX_STORE_EBADF = 9;
const POSIX_STORE_EINVAL = 22;

const POSIX_STORE_LOCK_SH = 0;
const POSIX_STORE_LOCK_EX = 1;
const POSIX_STORE_LOCK_UN = 2;

function posix_store_err(e) {
  return io_fail(Math.abs(e && typeof e.errno === "number" ? e.errno : POSIX_STORE_EIO));
}

function posix_store_path(path) {
  const name = io_bytes(path);
  if (name.includes(0)) {
    return { ok: false, code: POSIX_STORE_EINVAL };
  }
  return { ok: true, p: name.length > 0 ? Buffer.from(name) : "" };
}

function posix_store_unit_done() {
  return io_done({ $: CID(Unit) });
}

function posix_store_fsync(file) {
  try {
    require("fs").fsyncSync(file);
    return io_tup(file, posix_store_unit_done());
  } catch (e) {
    return io_tup(file, posix_store_err(e));
  }
}

function posix_store_fsync_dir(path) {
  const got = posix_store_path(path);
  if (!got.ok) {
    return io_fail(got.code);
  }
  const fs = require("fs");
  let fd = -1;
  try {
    fd = fs.openSync(got.p, fs.constants.O_RDONLY);
    try {
      fs.fsyncSync(fd);
    } catch (e) {
      const code = Math.abs(e && typeof e.errno === "number" ? e.errno : POSIX_STORE_EIO);
      if (code !== POSIX_STORE_EINVAL && code !== POSIX_STORE_EPERM && code !== POSIX_STORE_EBADF) {
        throw e;
      }
    }
    return posix_store_unit_done();
  } catch (e) {
    return posix_store_err(e);
  } finally {
    if (fd >= 0) {
      try {
        fs.closeSync(fd);
      } catch (_) {}
    }
  }
}

function posix_store_rename(from, to) {
  const a = posix_store_path(from);
  if (!a.ok) {
    return io_fail(a.code);
  }
  const b = posix_store_path(to);
  if (!b.ok) {
    return io_fail(b.code);
  }
  try {
    require("fs").renameSync(a.p, b.p);
    return posix_store_unit_done();
  } catch (e) {
    return posix_store_err(e);
  }
}

function posix_store_unlink(path) {
  const got = posix_store_path(path);
  if (!got.ok) {
    return io_fail(got.code);
  }
  try {
    require("fs").unlinkSync(got.p);
    return posix_store_unit_done();
  } catch (e) {
    return posix_store_err(e);
  }
}

// In-process advisory lock state for JS hosts (no kernel flock in Node fs).
// Tracks active locks by (dev:ino) key so concurrent async fibers in one JS
// runtime serialize without deadlocking.
const posix_store_locks = new Map();

function posix_store_inode_key(fd) {
  try {
    const st = require("fs").fstatSync(fd, { bigint: true });
    return `${st.dev}:${st.ino}`;
  } catch (_) {
    return null;
  }
}

function posix_store_flock_try(file, op, k) {
  const key = posix_store_inode_key(file);
  if (key === null) {
    return io_tup(file, io_fail(POSIX_STORE_EBADF));
  }
  let entry = posix_store_locks.get(key);
  if (!entry) {
    entry = { ex: null, sh: new Set() };
    posix_store_locks.set(key, entry);
  }
  if (op === POSIX_STORE_LOCK_UN) {
    if (entry.ex === file) entry.ex = null;
    entry.sh.delete(file);
    if (entry.ex === null && entry.sh.size === 0) {
      posix_store_locks.delete(key);
    }
    return io_tup(file, posix_store_unit_done());
  }
  if (op === POSIX_STORE_LOCK_SH) {
    if (entry.ex !== null && entry.ex !== file) {
      io_park_on(undefined, false, k, () => posix_store_flock_try(file, op, k), performance.now() + 1);
      return undefined;
    }
    if (entry.ex === file) entry.ex = null;
    entry.sh.add(file);
    return io_tup(file, posix_store_unit_done());
  }
  if (op === POSIX_STORE_LOCK_EX) {
    const otherSh = entry.sh.size > (entry.sh.has(file) ? 1 : 0);
    if ((entry.ex !== null && entry.ex !== file) || otherSh) {
      io_park_on(undefined, false, k, () => posix_store_flock_try(file, op, k), performance.now() + 1);
      return undefined;
    }
    entry.sh.delete(file);
    entry.ex = file;
    return io_tup(file, posix_store_unit_done());
  }
  return io_tup(file, io_fail(POSIX_STORE_EINVAL));
}

function posix_store_flock(file, op, k) {
  return posix_store_flock_try(file, Number(op), k);
}

io_eff(CID(fsync), posix_store_fsync);
io_eff(CID(fsync_dir), posix_store_fsync_dir);
io_eff(CID(rename), posix_store_rename);
io_eff(CID(unlink), posix_store_unlink);
io_eff(CID(flock_raw), posix_store_flock);
