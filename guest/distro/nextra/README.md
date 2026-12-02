# NextraOS

Debian 13 (trixie) **aarch64** distro image for unkernel — the Flaxia OS.

Derived from `guest/distro/debian`; adds `build-essential`, `gcc`, `g++`,
`make`, `binutils`, `python3`, `python3-pip`, `git`, `pkg-config` on top of
unkernel's base package set, and names the image `nextra`
(`/usr/lib/kw-distro` = `nextra`, image `nextra.erofs`).

```sh
kernel/build.sh base
guest/build.sh distro nextra
# -> vendor/build/distro/nextra.erofs + distros.json
```

Consume from Flaxia Studio with `createKernel({ distro: "<host>/nextra.erofs" })`.
SPDX-License-Identifier: GPL-2.0-or-later
