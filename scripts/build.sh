#!/usr/bin/env bash
# Builds Python 2.7.18 for one glibc baseline inside the matching Debian image.
# Invoked by .github/workflows/release.yml:
#
#   docker run --rm -v "$PWD:/work" -w /work \
#     -e PYTHON_VERSION -e GLIBC_VERSION -e ARCHIVED \
#     debian:<baseline> bash scripts/build.sh
set -euo pipefail

PYTHON_VERSION="${PYTHON_VERSION:-2.7.18}"
GLIBC_VERSION="${GLIBC_VERSION:?GLIBC_VERSION is required}"
ARCHIVED="${ARCHIVED:-0}"

# This repository supports Python 2.7.18 only.
if [ "$PYTHON_VERSION" != "2.7.18" ]; then
  echo "only Python 2.7.18 is supported (got $PYTHON_VERSION)" >&2
  exit 1
fi
PYTHON_URL="https://www.python.org/ftp/python/${PYTHON_VERSION}/Python-${PYTHON_VERSION}.tar.xz"
PYTHON_SHA256="b62c0e7937551d0cc02b8fd5cb0f544f9405bafc9a54d3808ed4594812edef43"

# Assert the container really is the requested glibc baseline.
libc="$(getconf GNU_LIBC_VERSION | awk '{print $2}')"
if [ "$libc" != "$GLIBC_VERSION" ]; then
  echo "container glibc $libc does not match requested $GLIBC_VERSION" >&2
  exit 1
fi

case "$(uname -m)" in
  x86_64)  ARCH=amd64 ;;
  aarch64) ARCH=arm64 ;;
  *) echo "unsupported architecture: $(uname -m)" >&2; exit 1 ;;
esac

PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT_DIR="$PROJECT_ROOT/dist"
NAME="python-v${PYTHON_VERSION}-glibc${GLIBC_VERSION}-linux-${ARCH}"

echo "== build $NAME"

# --- toolchain -----------------------------------------------------------
if [ "$ARCHIVED" = "1" ]; then
  sed -i \
    -e 's|deb.debian.org/debian|archive.debian.org/debian|g' \
    -e 's|security.debian.org/debian-security|archive.debian.org/debian-security|g' \
    -e '/-updates/d' \
    -e '/-backports/d' \
    /etc/apt/sources.list
  apt_opts="-o Acquire::Check-Valid-Until=false -o Acquire::AllowInsecureRepositories=true"
  inst_opts="--allow-unauthenticated"
  apt-get $apt_opts update
else
  apt_opts=""
  inst_opts=""
  apt-get -o Acquire::Retries=3 update
fi
apt_install() { apt-get $apt_opts install -y $inst_opts --no-install-recommends "$@"; }

apt_install \
  build-essential ca-certificates curl xz-utils file patchelf \
  zlib1g-dev libbz2-dev libsqlite3-dev libssl-dev libffi-dev \
  libreadline-dev libgdbm-dev libncurses-dev libexpat1-dev uuid-dev
apt_install libgdbm-compat-dev || true
apt_install libcrypt-dev || true
rm -rf /var/lib/apt/lists/*

# --- fetch + compile -----------------------------------------------------
rm -rf /tmp/python-build /tmp/stage /tmp/pkgroot /tmp/Python.tar.xz
mkdir -p /tmp/python-build
curl --retry 3 --retry-delay 2 -fsSL -o /tmp/Python.tar.xz "$PYTHON_URL"
echo "${PYTHON_SHA256}  /tmp/Python.tar.xz" | sha256sum -c -
tar -xJf /tmp/Python.tar.xz -C /tmp/python-build --strip-components=1

cd /tmp/python-build
./configure --prefix=/usr/local --with-ensurepip=no
make -j"$(nproc)"
make install DESTDIR=/tmp/stage
/tmp/stage/usr/local/bin/python2.7 -m ensurepip --upgrade
test -f /tmp/stage/usr/local/bin/pip2.7

# --- package -------------------------------------------------------------
# The tree is relocatable: non-glibc shared libraries are bundled into lib/ and
# every ELF gets a relative RUNPATH. Only glibc is left as a system dependency.
mkdir -p "/tmp/pkgroot/${NAME}" "$OUT_DIR"
cp -a /tmp/stage/usr/local/. "/tmp/pkgroot/${NAME}/"
PKG="/tmp/pkgroot/${NAME}"

# Entry-point scripts get an absolute interpreter path from install/ensurepip.
# Use env so they keep working after extracting the archive elsewhere.
while IFS= read -r -d '' f; do
  if head -c 2 -- "$f" | grep -q '^#!'; then
    first="$(head -n 1 -- "$f")"
    case "$first" in
      *python2.7*) sed -i '1s|^#!.*|#!/usr/bin/env python2.7|' "$f" ;;
      *python2*)   sed -i '1s|^#!.*|#!/usr/bin/env python2|' "$f" ;;
    esac
  fi
done < <(find "$PKG/bin" -maxdepth 1 -type f -print0)

GLIBC_LIB_RE='^(linux-vdso\.so\.[0-9]+|ld-linux[^/]*\.so\.[0-9]+|libc\.so\.6|libm\.so\.6|libmvec\.so\.1|libdl\.so\.2|libpthread\.so\.0|librt\.so\.1|libutil\.so\.1|libresolv\.so\.2|libanl\.so\.1|libBrokenLocale\.so\.1|libthread_db\.so\.1)$'
mkdir -p "$PKG/lib"

# Find the Debian package owning a bundled library. Debian's usrmerge makes
# /lib and /usr/lib interchangeable on disk but not always in dpkg's database,
# so try the ldd path, its realpath, and both /lib <-> /usr/lib variants.
pkg_of_lib() {
  local lib="$1" cand pkg
  for cand in "$lib" \
              "$(realpath "$lib" 2>/dev/null || true)" \
              "$(echo "$lib" | sed 's|^/usr/lib/|/lib/|')" \
              "$(echo "$lib" | sed 's|^/lib/|/usr/lib/|')"; do
    [ -z "$cand" ] && continue
    pkg="$(dpkg -S "$cand" 2>/dev/null | head -1 | cut -d: -f1)" || pkg=""
    if [ -n "$pkg" ]; then
      printf '%s' "$pkg"
      return 0
    fi
  done
  return 1
}

find "$PKG" -type f \( -name '*.so' -o -name '*.so.*' -o -perm -111 \) \
  -exec file {} + 2>/dev/null | awk -F: '/ELF/ {print $1}' | sort -u > /tmp/elf-queue
: > /tmp/bundled-libs
: > /tmp/bundled-licenses
while [ -s /tmp/elf-queue ]; do
  f="$(head -n 1 /tmp/elf-queue)"
  sed -i '1d' /tmp/elf-queue
  while IFS= read -r lib; do
    base="$(basename "$lib")"
    printf '%s\n' "$base" | grep -qE "$GLIBC_LIB_RE" && continue
    grep -qxF "$base" /tmp/bundled-libs && continue
    cp -L "$lib" "$PKG/lib/$base"
    printf '%s\n' "$base" >> /tmp/bundled-libs
    printf '%s\n' "$PKG/lib/$base" >> /tmp/elf-queue

    # Ship the license text of every bundled third-party library.
    pkg="$(pkg_of_lib "$lib" || true)"
    if [ -n "$pkg" ] && ! grep -qxF "$pkg" /tmp/bundled-licenses; then
      cop="/usr/share/doc/$pkg/copyright"
      if [ -f "$cop" ]; then
        mkdir -p "$PKG/share/doc/$pkg"
        cp -L "$cop" "$PKG/share/doc/$pkg/copyright"
        printf '%s\n' "$pkg" >> /tmp/bundled-licenses
      fi
    fi
  done < <(ldd "$f" 2>/dev/null | awk '/=> \// {print $3}' | sort -u)
done

find "$PKG" -type f \( -name '*.so' -o -name '*.so.*' -o -perm -111 \) \
  -exec file {} + 2>/dev/null | awk -F: '/ELF/ {print $1}' | sort -u > /tmp/elfs
while IFS= read -r f; do
  case "$f" in
    "$PKG"/lib/python2.7/lib-dynload/*) rp='$ORIGIN/../../../lib' ;;
    "$PKG"/bin/*)                       rp='$ORIGIN/../lib' ;;
    "$PKG"/lib/*)                       rp='$ORIGIN' ;;
    *) echo "unhandled ELF location: $f" >&2; exit 1 ;;
  esac
  patchelf --set-rpath "$rp" "$f"
done < /tmp/elfs

# Every NEEDED entry must resolve inside the build container; otherwise the
# archive would be broken on a clean target host.
while IFS= read -r f; do
  if ldd "$f" 2>/dev/null | grep -q 'not found'; then
    echo "unresolved shared library in $f" >&2
    ldd "$f" | grep 'not found' >&2
    exit 1
  fi
done < /tmp/elfs

PYTHONDONTWRITEBYTECODE=1 "$PKG/bin/python2.7" - <<'PY'
import sys, ssl, sqlite3, zlib, bz2, ctypes, hashlib, json, readline
assert sys.version.startswith('2.7.18'), sys.version
con = sqlite3.connect(':memory:')
con.execute('create table t(a)')
con.execute('insert into t values (1)')
assert con.execute('select a from t').fetchone() == (1,)
assert zlib.decompress(zlib.compress('abc')) == 'abc'
assert hashlib.sha256('abc').hexdigest() == (
    'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad')
assert ssl.OPENSSL_VERSION
assert ctypes.CDLL(None)
print 'smoke: OK', sys.version.split()[0], sys.prefix
PY

rm -f "$OUT_DIR/$NAME.tar.xz"
tar -C /tmp/pkgroot --owner=0 --group=0 --numeric-owner \
  -cJf "$OUT_DIR/$NAME.tar.xz" "$NAME"
ls -lh "$OUT_DIR/$NAME.tar.xz"
