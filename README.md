# python2-binary

Build portable Python 2.7.18 binaries for different glibc baselines
via GitHub Actions and publish them as GitHub Releases.
Only Python 2.7.18 is supported.

## Usage

Trigger **Actions → Release Python 2 binary → Run workflow** with:

- `python_version`: `2.7.18`
- `glibc_version`: `2.28`, `2.31`, `2.36`, or `2.41` (maps to Debian 10/11/12/13)

The workflow compiles Python in the matching Debian container,
bundles third-party shared libraries with a relative `RUNPATH` 
(so only glibc remains a system dependency), and uploads archives for
both amd64 and arm64 (`python-v2.7.18-glibc<version>-linux-<arch>.tar.xz`)
to a Release.

## License

The build scripts in this repository are MIT-licensed.

The released binaries carry their own licenses:
Python is under the PSF License v2 (`lib/python2.7/LICENSE.txt`),
and bundled third-party libraries keep their copyright texts in
`share/doc/<package>/copyright`.
