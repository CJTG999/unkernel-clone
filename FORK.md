# TeamFlaxia/unkernel — Flaxia fork

This is TeamFlaxia's fork of [pithings/unkernel](https://github.com/pithings/unkernel).

**Update target is this fork, not upstream.** Everything we ship comes from
`TeamFlaxia/unkernel`, consumed as a git tag (see below).

## Fork sync

- `origin` → `https://github.com/TeamFlaxia/unkernel`
- `upstream` → `https://github.com/pithings/unkernel` (fetch-only; we never push to it)
- **Sync only when upstream updates.** When `pithings/unkernel` moves, pull it
  into `main`, rebuild `dist`, and cut a new tag:

```sh
git fetch upstream
git merge upstream/main        # resolve any Flaxia-specific changes
# rebuild dist (Node >=24, Zig 0.16, clang >=21, ninja, bc, pnpm)
pnpm install && pnpm build     # after kernel/guest rebuild as needed
git add dist package.json && git commit -m "dist: rebuild for vX.Y.Z"
git tag vX.Y.Z && git push origin main vX.Y.Z
```

We do not run continuous sync; Flaxia pins a tag.

## dist + tag

- `dist/` **is committed** (SDK `web.mjs`/`node.mjs`, `unkernel.wasm`,
  `virgl.*`, `kwvk-naga.wasm`). No `prepare` build for consumers.
- Consumers install `"unkernel": "github:TeamFlaxia/unkernel#vX.Y.Z"`.
- The `dist` build itself needs Node >=24, Zig 0.16, clang >=21, ninja, bc,
  pnpm and a full `kernel/build.sh` + `guest/build.sh`; it runs in our CI /
  locally, not in the consumer.

## NextraOS

Debian 13 aarch64 base; see `guest/distro/nextra`. Image `nextra.erofs`.
