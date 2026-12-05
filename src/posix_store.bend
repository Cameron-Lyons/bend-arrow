import Base
import ./file_bytes.bend as F

# Native POSIX durability and file-locking primitives isolated from all pure
# codec/SQL/WAL-framing modules. C implements real fsync(2), flock(2),
# rename(2), unlink(2), and directory fsync; JS provides a Node/Bun twin.

def fsync(file: File) -> IO(File & F.Outcome(Unit)):
  import "./effs/posix_store.c"
  import "./effs/posix_store.js"

def fsync_dir(dir: String) -> IO(F.Outcome(Unit)):
  import "./effs/posix_store.c"
  import "./effs/posix_store.js"

def rename(from: String, to: String) -> IO(F.Outcome(Unit)):
  import "./effs/posix_store.c"
  import "./effs/posix_store.js"

def unlink(path: String) -> IO(F.Outcome(Unit)):
  import "./effs/posix_store.c"
  import "./effs/posix_store.js"

# op: 0 = LOCK_SH, 1 = LOCK_EX, 2 = LOCK_UN
def flock_raw(file: File, op: U32) -> IO(File & F.Outcome(Unit)):
  import "./effs/posix_store.c"
  import "./effs/posix_store.js"

def flock_sh(file: File) -> IO(File & F.Outcome(Unit)):
  flock_raw(file, 0)

def flock_ex(file: File) -> IO(File & F.Outcome(Unit)):
  flock_raw(file, 1)

def funlock(file: File) -> IO(File & F.Outcome(Unit)):
  flock_raw(file, 2)

# Pure lexical parent directory extraction for fsync_dir after atomic rename.
def strip_trailing_slashes_rev(rev: String) -> String:
  match rev:
    case SCon{Chr{47}, rest}: strip_trailing_slashes_rev(rest)
    case other: other

def drop_basename_rev(rev: String) -> String:
  match rev:
    case SNil{}: ""
    case SCon{Chr{47}, rest}: rest
    case SCon{_, rest}: drop_basename_rev(rest)

def parent_from_cleaned(abs: Bool, cleaned: String) -> String:
  match cleaned:
    case SNil{}: Bool.pick(String, abs, "/", ".")
    case s: String.reverse(s)

def parent_from_rev(abs: Bool, rev_dir: String) -> String:
  parent_from_cleaned(abs, strip_trailing_slashes_rev(rev_dir))

def parent_dir(+path: String) -> String:
  +abs = String.starts_with(path, "/")
  parent_from_rev(abs, drop_basename_rev(strip_trailing_slashes_rev(String.reverse(path))))

def sync_parent(path: String) -> IO(F.Outcome(Unit)):
  fsync_dir(parent_dir(path))

def close_unlocked(pair: File & F.Outcome(Unit)) -> IO(Unit):
  (f, _) = pair
  File.close(f)

def unlock_and_close(file: File) -> IO(Unit):
  do IO<Unit>:
    pair : File & F.Outcome(Unit) <- funlock(file)
    close_unlocked(pair)

# Write bytes to an open file, fsync the descriptor before closing, then close.
def finish_sync(pair: File & F.Outcome(Unit)) -> IO(F.Outcome(Unit)):
  (f, res) = pair
  do IO<F.Outcome(Unit)>:
    File.close(f)
    return res

def after_write_sync(pair: File & F.Outcome(Unit)) -> IO(F.Outcome(Unit)):
  (f, written) = pair
  match written:
    case Fail{err}:
      do IO<F.Outcome(Unit)>:
        File.close(f)
        return Fail{err}
    case Done{_}:
      do IO<F.Outcome(Unit)>:
        synced : File & F.Outcome(Unit) <- fsync(f)
        finish_sync(synced)

def write_and_fsync(file: File, bytes: F.Bytes) -> IO(F.Outcome(Unit)):
  do IO<F.Outcome(Unit)>:
    pair : File & F.Outcome(Unit) <- File.write_bytes(file, bytes)
    after_write_sync(pair)

# Ignore ENOENT/errors during best-effort temp-file cleanup.
def unlink_quiet(path: String) -> IO(Unit):
  do IO<Unit>:
    _ : F.Outcome(Unit) <- unlink(path)
    return Unit{}
