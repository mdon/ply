# Changelog

All notable changes to this project are documented here.
The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [0.1.0] - 2026-08-21

Initial release.

### Added

- `Ply.info/1` — parse only the header, reading at most 1 MiB regardless of
  file size. Exposes `data_offset` so callers can read the body themselves.
- `Ply.read/2` — decode a whole file into string-keyed maps, with `:only` to
  skip unwanted elements.
- `Ply.stream!/3` — lazily stream one element's rows, with a configurable
  chunk size.
- `Ply.columns!/3` — decode a fixed-width element into one packed binary per
  property, normalised to little-endian, for handoff to `Nx` without a copy.
- `Ply.write/4` — write ASCII or binary files from any Enumerable of rows.
- ASCII, binary little-endian, and binary big-endian bodies.
- Accepts both specification type names (`char`, `float`, …) and the
  explicit-width aliases real tools emit (`int8`, `float32`, …).
- Non-finite floats decode to `:nan` / `:infinity` / `:neg_infinity` rather
  than raising, since BEAM floats cannot represent them and real
  Gaussian-splat exports contain them.
- Header terminators are located byte-exactly across LF, CRLF, and lone CR,
  so binary bodies are not shifted by a stray carriage return.
- `Ply.Error` carries byte offset, element, row, and property.
