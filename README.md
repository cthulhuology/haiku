# Forth Haiku — native GPU shaders

Render [Forth Salon](https://forthsalon.appspot.com/) style **Forth haikus** as
native GPU shaders. A haiku is a tiny stack program evaluated once per pixel to
produce a colour; this project compiles it to a GLSL fragment shader **in pure
Forth** and runs it full-screen through [raylib](https://www.raylib.com/), with
hot reload and the ability to download haikus straight from the web.

It's a native (SwiftForth + raylib, no browser) reimplementation of the
`Forth → GLSL` pipeline the browser Forth-Haiku / Forth Salon use.

<p>
<img src="docs/invaders.png"  width="49%" alt="SPACE INVADERS haiku">
<img src="docs/torus.png"     width="49%" alt="3D wire torus haiku">
</p>
<p>
<img src="docs/amiga.png"     width="49%" alt="Amiga Boing Ball haiku">
<img src="docs/fingers.png"   width="49%" alt="spiral haiku">
</p>

## Demo

[![Forth Haiku demo video](https://img.youtube.com/vi/jcWpzIMN3wI/maxresdefault.jpg)](https://youtu.be/jcWpzIMN3wI)

▶ Watch it run: https://youtu.be/jcWpzIMN3wI

## Example

`salon/minimal.forth`:

```forth
x y t sin 2 / 0.5 +
```

Leaves three values on the stack (red = x, green = y, blue = an animated
`sin(t)/2 + 0.5`) → an animated gradient.

```sh
./haiku salon/minimal.forth     # edit the file while it runs: hot reload. Esc/Q to quit.
```

## How it works

A haiku compiles inside a `[glsl … glsl]` block that swaps the Forth search
order (mirroring the `[x86 … x86]` trick in `asm/x86_64.f`), so the haiku words
(`x`, `+`, `z*`, `if` …) are real Forth words in a `glsl` wordlist. Running them
emits GLSL into a buffer; a custom numeric *recognizer* turns literals into GLSL
floats; `:`/`;` and `( )`/`\` comments come free from Forth itself. The result is
a GLSL 330 fragment shader handed to raylib's `LoadShaderFromMemory`, drawn on a
full-screen quad. See **DESIGN.md** for the full architecture and **gotcha.md**
for the hard-won lessons.

## Dependencies

- **[SwiftForth](https://www.forth.com/swiftforth/)** (`sf` / `sf64` on your PATH)
- **libraylib** and **libcurl** shared libraries
- Sibling Forth repos (all github.com/cthulhuology), expected under `~/forth/`:
  - [`ffi.f`](https://github.com/cthulhuology/ffi.f) — SysV FFI/struct support
  - [`raylib.f`](https://github.com/cthulhuology/raylib.f) — raylib bindings
  - [`curl.f`](https://github.com/cthulhuology/curl.f) — libcurl bindings + the
    `need` package manager (see below)

> **Dependency resolution:** the build no longer uses hard-coded include paths.
> `build.f` bootstraps the `need` package manager from `curl.f/pkg.f` and pulls
> its dependencies by name (`need cthulhuology/raylib.f/linux/raylib.f`, etc.).
> `need` prefers your local checkout in `~/forth/<repo>`, falling back to a cache
> in `~/.forth-pkg/` that it fills by downloading from github. So you only need
> `curl.f` checked out to bootstrap — the rest is fetched on demand — and the
> build works from any directory, on any account. Clone the repos under their
> real names (no `ffi` rename). See `curl.f`'s README for details.

## Install

```sh
# system libs (Debian/Ubuntu names shown; use your package manager)
sudo apt install libraylib-dev libcurl4-openssl-dev
# ...and install SwiftForth from forth.com

mkdir -p ~/forth && cd ~/forth
git clone https://github.com/cthulhuology/curl.f        # provides the `need` package manager
git clone https://github.com/cthulhuology/haiku         # this repo

# ffi.f and raylib.f are fetched on demand by `need` into ~/.forth-pkg/,
# or clone them under ~/forth/ too if you want local working copies:
#   git clone https://github.com/cthulhuology/ffi.f
#   git clone https://github.com/cthulhuology/raylib.f

cd haiku && make                                        # builds ./haiku
```

## Usage

```sh
./haiku salon/invaders.forth                            # a local haiku file
./haiku salon                                          # play salon/*.forth in gallery order
./haiku salon 12                                       # same, 12 seconds on each haiku
./haiku --samples salon                                # write missing salon/samples/*.png
./haiku https://forthsalon.appspot.com/haiku-view/<id>  # a Forth Salon page
./haiku https://host/path/some.forth                    # any raw-text haiku URL
```

- **Hot reload** — edit the haiku file while it runs and the shader rebuilds.
- **Esc** or **Q** quits. In the slideshow, **Right** / **N** skips ahead, **Left** / **P** goes back, **Space** pauses, **F11** is fullscreen.
- Each haiku stays up for 8 seconds unless you pass a different dwell.
- A Forth Salon `haiku-view` URL is HTML; the runner extracts the source from the
  page's hidden `<textarea>` and unescapes it. A raw `.forth` URL passes through.

## Examples (`salon/`)

| file | what it is |
|------|------------|
| `minimal`   | animated gradient |
| `lightdrop` | coloured light gradient |
| `candy`     | flowing candy stripes |
| `invaders`  | Space Invaders grid + ship + bullet |
| `fingers` / `eyes` | hypnotic spirals |
| `torus`     | 3D wireframe torus (complex `z*`) |
| `planet`    | spaceship over a scrolling landscape |
| `amiga`     | the Amiga Boing Ball |
| `kolovrat`  | centred radial sun |

Plus `primrose.forth`, `larson.forth`, `test.forth` in the repo root.

The rest of `salon/` is the public Forth Salon gallery without the haikus
that call `audio`, that this compiler rejects, or that render as a solid
color (2686 pages, 2499 programs).
`salon/catalog.tsv` maps each gallery page to its file, author, and which
words it uses. The short names in the table are those same haikus, already
cleaned up. Identical programs share one file.

## Word support

Implements the full [Forth Salon word list](https://forthsalon.appspot.com/word-list):
inputs (`x y t dt mx my button buttons`), memory (`@ !`), the stack, comparison,
logic and arithmetic words, math (`sin cos tan log exp sqrt floor ceil abs
atan2 pow ** mod negate pi`), complex (`z+ z*`), control flow (`if else then`),
`:`/`;` and comments.

`t` is local seconds since midnight, with a fractional second, matching Forth
Salon. `random` is the salon's per-pixel hash (a `seed` chained through `gsin`,
time, and the pixel). `dt` is the frame delta.

Not yet wired up (compile with a warning, no texture/audio source):
`sample`, `bwsample`, `audio`.

## License

MIT — see [LICENSE](LICENSE).
