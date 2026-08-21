# ply

> ⚠️ **STATUS: planned, nothing built yet.** Note exists so the reasoning isn't lost. Created 2026-08-21.

Reader and writer for the **PLY** (Stanford Polygon) format in pure Elixir — ASCII and binary, little- and big-endian.

## Why this exists

**hex.pm has nothing.** Verified 2026-08-21: zero packages for PLY, point clouds, or splats; the name `ply` is free (the hits on a `ply` search are `aplyid`, `plymio_*`, an email-reply parser — all unrelated).

PLY is small, old, well-specified, and still everywhere: 3D scanning, 3D printing, research datasets, and — the reason it surfaced here — **Gaussian splat training output**.

## Build this first, and build it properly

`splat_tools`'s `inspect_ply/1` **is this package's core.** Rather than burying PLY parsing inside a splat-specific tool, build it here and have [`splat_tools`](../splat_tools/) depend on it. That makes this the foundation package of the set, and it's the recommended starting point for the whole effort — small, closed surface, finishable, and needed regardless.

## The one design decision that matters: two very different file sizes

- **Ordinary PLY** (a mesh, a printed model, a small scan) — kilobytes to a few MB. Parse it fully into memory; no problem.
- **Gaussian splat PLY** — **62 float32 per vertex = 248 bytes/splat**, so 1 GB ≈ 4.2M splats ≈ **260 million float extractions**. Never parse this eagerly.

So the API must offer both:

```elixir
Ply.info(path)          # header only — element counts, property names/types. Cheap, always safe.
Ply.read(path)          # full parse. Fine for normal files.
Ply.stream(path)        # lazy per-element stream for large files.
Ply.write(path, data, format: :binary_little_endian)
```

`Ply.info/1` is the piece `splat_tools` needs as its admission gate: read the ASCII header (terminated by `end_header\n`), confirm `format binary_little_endian`, check for `f_dc_0`/`opacity`/`scale_0`/`rot_0`, count `f_rest_*` to derive SH bands, read `element vertex N`.

## Pure Elixir or a Rust NIF?

**The quorum split on this** (2026-08-21): two panelists wanted Rust NIFs for the heavy paths, one argued binary pattern matching is a natural BEAM fit.

**Position: pure Elixir, and benchmark before reaching for a NIF.** Fixed-width binary records are precisely what BEAM binary pattern matching is good at, and normal PLY files are small. The genuinely huge files are splat PLYs — and the answer there is *don't parse the body at all* (stream it, or let `splat-transform` handle it), not "parse it faster in Rust." Adding `rustler` would cost every user a toolchain for a case the design should avoid. Revisit only with a benchmark that shows a real user hitting a real wall.

## Scope

**In:** header parse, full read, lazy stream, write, ASCII + binary LE/BE, standard property types, comments/obj_info preserved.
**Out:** mesh operations (that's a different package), splat-specific semantics (→ `splat_tools`), format conversion (→ `gltf` / `point_cloud`).

## Context

Quorum rank 4/8 — real gap, unanimous. Vault: [[Hex Package Ideas]], [[Understanding Gaussian Splats]] (§7b explains the 62-float layout).
