# Gotchas & Lessons Learned

Notes from building the native Forth-Haiku port (`haiku.f` + `build.f`). These are
the things that cost real debugging time, written down so the next person (or the
next LLM) doesn't rediscover them the hard way.

---

## 1. A `package` stays in the search order for its whole definition

This is the big one — it bit me three separate times.

`PACKAGE glsl` opens a wordlist and does an implicit `+ORDER`. That wordlist stays
in the search order until `END-PACKAGE`, **including after `PUBLIC`**. `PUBLIC` only
flips *where new definitions are filed* (`SET-CURRENT`), it does **not** take the
package back out of the search order.

Consequence: inside the package we define haiku primitives named `!`, `@`, `+`, `-`,
`<`, `=`, `if`, ... Those shadow the Forth words of the same name for the rest of the
file. So a perfectly innocent line in a *later* word:

```forth
: [glsl   ... new-shader ...  0 vsp ! ... ;
```

compiles `!` as the **haiku store word** (which pops the compile-time value stack),
not Forth's `!`. At runtime it underflows the value stack and segfaults — far from
where the real mistake is.

**Symptom:** `value stack underflow` or a segfault in a word that "obviously" doesn't
touch the value stack. The reported word is usually the *caller* (`[glsl`, `shaderz`),
not the shadowed operator.

**Fix / rule:** any word that must use the *Forth* meaning of a name the package
later redefines has to be defined **before** that redefinition, and the public API
calls those early helpers. In this codebase: `new-shader`, `shader-end`, `shlen@`,
`save-rec`, `rest-rec`, `eval-lines` are all defined up top precisely so they capture
Forth's `! @ + - if ...` before the haiku primitives shadow them.

Order within the file therefore matters a lot:
1. machinery + helpers (capture Forth semantics)
2. the recognizer and `prefix`/`emit-rgba`/`if`/`else`/`then` support (still Forth `=`/`<`)
3. **then** the haiku primitives that shadow (`dup + - @ ! if ...`)
4. `public` wrappers that only call step-1/2 words

If you add a new public word, double-check every operator in its body resolves to
Forth and not to a haiku primitive.

---

## 2. `DrawRectangle` does **not** give you a 0..1 `fragTexCoord`

The plan was to map haiku `x`/`y` to `fragTexCoord.x/.y`, like the old WebGL renderer
used `tpos`. But raylib's `DrawRectangle` draws the shapes-atlas quad with a **single
constant texel coordinate** — `fragTexCoord` is the *same value for every pixel*.

**Symptom:** the whole screen is one flat color (our first gradient test was a uniform
olive instead of a ramp).

**Fix:** derive coordinates from `gl_FragCoord` (the real pixel position) divided by a
`resolution` uniform that `build.f` sets to the window size each frame:

```glsl
x -> (gl_FragCoord.x / resolution.x)
y -> (gl_FragCoord.y / resolution.y)
```

`gl_FragCoord.y` is 0 at the **bottom** in OpenGL, which happens to match the old
WebGL `tpos.y` orientation, so no flip is needed for the shader coordinates. (The
*mouse* Y still needs flipping, since window pixels are top-down.)

Alternative if you ever want `fragTexCoord` to work: draw a render-texture or a
textured quad with explicit 0..1 corner UVs instead of `DrawRectangle`.

---

## 3. `[char] 10` is the character `'1'`, not a newline

`[char]` parses the next **word** and takes its **first character**. `[char] 10`
therefore gives `'1'` (ASCII 49), not newline (ASCII 10).

**Symptom:** `eval-lines` never found line breaks, so `scan` treated the whole file as
one line, `\` comments ate everything, and tokens went missing.

**Fix:** use the plain number: `10 scan` (or `#10`). Use `[char]` only for literal
printable characters like `[char] .`.

---

## 4. `\` comments under `EVALUATE` swallow the whole string

`EVALUATE` presents its argument as a *single line* (no line structure). A `\` comment
skips to the end of the **parse area**, i.e. the end of the entire evaluated string —
so `\ Primrose haiku` on line 1 comments out the rest of the file.

**Symptom:** a haiku whose first line is a comment compiles to nothing (`vec4(0,0,0,1)`);
one with a trailing `\` comment stops after that line.

**Fix:** split on newline and `EVALUATE` one line at a time (`eval-lines`). Forth's
global `STATE` persists across the calls, so multi-line colon definitions still work.

---

## 5. Return-stack juggling around `EVALUATE`

`eval-lines` keeps the "rest of buffer" cursor on the return stack (`2>R ... EVALUATE
... 2R>`) while it calls `EVALUATE`. That's fine **because** the haiku words push to
our *own* value stack, not the Forth data stack, and `EVALUATE` balances its own
return-stack frame. If haiku words had pushed to the Forth data/return stack, this
would have collided. Keep the compile-time model stack separate from Forth's stacks.

---

## 6. Inline stack comments: `( ) R: x` is **code**, not a comment

Writing `( a linelen ) R: na nu` closes the comment at `)` and then tries to execute
`R:` and `nu` as words.

**Symptom:** `R: ?` "undefined word" at compile time, pointing at the end of a line
whose comment "looks fine".

**Fix:** keep the whole note inside one paren: `( a linelen; R: na nu )`.

---

## 7. SwiftForth FFI: struct-returning functions take a hidden result pointer

raylib functions that return a struct (e.g. `LoadShaderFromMemory ( a a -- {16} )`,
`LoadShader`) are called with the **result buffer address pushed first**, and they
return that address, which you then `DROP`:

```forth
CREATE shd 64 ALLOT
shd 0 shaderz LoadShaderFromMemory drop   \ shd <- Shader struct
```

Afterwards pass `shd` (its address) wherever the API wants the `{16}` Shader by value:
`shd BeginShaderMode`, `shd z" time_val" GetShaderLocation`, etc. Pattern copied from
`~/forth/raylib.f/linux/examples/shaders/shaders_hot_reloading.f`.

Also: uniform **values** are passed by address, as 32-bit floats. Store with `sf!`
(single precision) into a 4-byte cell and pass that address to `SetShaderValue`. Don't
use `float+` to step between them — on this system a Forth float is 8 bytes; our
uniform floats are 4, so advance by `4 +`.

---

## 8. Literals inside a colon definition must be pushed at *run* time

A haiku like `: i ... 0.5 - ... ;` has a literal inside a colon def. The literal
recognizer must not push onto the compile-time value stack *when the definition is
being compiled* — it must compile a push that fires when the word later runs.

The fix is to make the recognizer's translator table state-aware (like the kernel's
float recognizer): the recognizer leaves the literal string on the stack, and the
translator's **interpret** xt does `vpush` now, while its **compile** xt does
`POSTPONE SLITERAL  POSTPONE vpush` so the push is compiled into the definition.

Two sub-traps here:
- `SLITERAL` is immediate, so writing it bare in the compile-xt executes it during
  *that word's* compilation (on garbage). Use `POSTPONE SLITERAL`.
- The string the recognizer hands to `SLITERAL` must live in a **stable** buffer, not
  the transient `WORD` buffer: `SLITERAL` compiles into the dictionary at `HERE`, and
  if the source aliases `HERE` it gets clobbered mid-copy. Symptom: `0.5` comes out as
  `sf` + garbage in the GLSL and the shader fails to compile. Copy the normalised
  literal into a fixed buffer before returning it. (Integer literals already went
  through a fixed `litbuf`, which is why they worked and decimals didn't.)

## 9. You can't carry an open colon definition across EVALUATE calls

First attempt evaluated the haiku line by line (to keep `\` comments line-local, see
#4). That segfaults on a multi-line colon definition like invaders' `: l <newline>
... <newline> ;` — SwiftForth can't continue an open `:` across separate `EVALUATE`
calls.

Fix: preprocess instead. One pass strips `\` and `( )` comments and folds newlines to
spaces, producing a single clean line that is `EVALUATE`d once. That solves both the
comment-swallow problem *and* multi-line definitions.

## 10. CASE's selector must be on top of the stack

`CASE ... OF ... ENDCASE` compiles `OVER = IF DROP ...`, so the selector has to be the
top item and nothing of yours may sit beneath it. The strip pass did `ch pstate CASE`
with the character `ch` underneath; `OVER` then grabbed `ch`, every branch mis-fired,
and it scribbled past the output buffer. Rewrote it as plain nested `IF`/`ELSE`.

## 11. libcurl callbacks get their args via _PARAM_n, not the data stack

SwiftForth's `CALLBACK:` runs your xt when C calls back, but the C arguments are NOT
left on the Forth stack — fetch them with `_PARAM_0 .. _PARAM_5` (or `6PARAMS`). A
libcurl write callback is `(char *ptr, size_t size, size_t nmemb, void *userdata)`:

```forth
: (dl-cb) ( -- n )
   _PARAM_1 _PARAM_2 *  >r            \ n = size*nmemb
   _PARAM_0  dlbuf dllen @ +  r@ move  \ append ptr
   r@ dllen +!  r> ;                   \ return n (bytes consumed)
' (dl-cb) 0 CALLBACK: dl-cb
```

Reading the stack args instead corrupts the dictionary. Also: a URL has `://`; detect
that (not a `http` prefix) so `file://` and `https://` both route to the downloader.

## 12. A bad shader fails silently -- black screen

If the generated GLSL has a syntax error, `LoadShaderFromMemory` logs a `WARNING:
SHADER: ... Failed to compile` and raylib falls back to a default program -> you get a
black (or wrong) screen with no Forth-side error. When a haiku renders black, check
raylib's stderr for the shader compile error and dump the generated GLSL (`.shader`)
to find the offending line/column.

## 13. Haikus redefine primitives -- latest definition must win

Many Forth Salon haikus remap coordinates by redefining a primitive, e.g.
`: x x 4 * 2 - t z + ;` or `: x x .5 - ;` (the body's `x` is the old primitive;
the new `x` is what the rest of the haiku uses -- standard Forth, since the new
definition is smudged until `;`).

The `[glsl` search-order trick breaks this: with `glsl +order`, the glsl `x`
primitive is searched *first* and permanently shadows the haiku's own `x`, so the
remap is silently ignored. Symptom: the haiku renders in one quadrant ("1/4 of the
image") because it's drawing raw 0..1 coordinates where it expected a scaled/centered
range.

Fix: give each haiku a FRESH wordlist, put it in the search order *before* glsl, and
`SET-CURRENT` it so the haiku's colon definitions land there. Now `: x ... ;`
redefines `x` ahead of the primitive, and the body still binds to the primitive.
Fresh-per-haiku so one haiku's redefinitions don't leak into the next (and so hot
reload starts clean). `open-order`/`close-order` in haiku.f; remember they run `!`/`@`
so they must be defined before those names are shadowed (see #1).

This is also why `: 2dup over over ;` and friends in some haikus are harmless -- they
now really do redefine, but to the same thing.

## 14. Salon's `t` is seconds since midnight

Forth Salon's `GetTime()` packs local hours, minutes, seconds and milliseconds
into seconds since midnight. It is not a stopwatch. `dt` there is the
difference of successive readings, and that difference goes negative at
midnight.

`build.f` writes the same clock into `time_val`: `gettimeofday` plus
`localtime`, so the value is local seconds since midnight with a fractional
second. `dt` is raylib's `GetFrameTime` (the frame delta) and stays
non-negative across midnight. raylib's own `GetTime()` is only the slideshow
dwell clock.

`sin` / `cos` / `tan` go through `gsin` / `gcos` / `gtan`
(`sin(mod(v, 2π))`). Salon rewrites `random()` into a seed hash and then
renames every `sin` to `gsin`, so the hash uses `gsin` too. `seed` is a local
that WebGL leaves unset; drivers zero it, and the shader here sets
`float seed=0.0`. On a square window the pixel term matches salon's `tpos`
(0 at the bottom-left, 1 at the top-right):

```
seed = fract(gsin(104053.0*seed + mod(time_val, 100003.0)
            + 101869.0*x + 102533.0*y) * 103723.0)
```

A wide salon canvas stretches the longer side past 1. This runner's windows
are square (512 and 800), so `x` and `y` stay in 0..1.

## 15. Forth stays out of the haiku search order

Salon turns unknown tokens into `0.0`, including host words like `i`, `time`
and `begin`. Those stay out of the search order (`open-order` is the fresh
haiku wordlist, then `glsl`). Two host words are republished, because salon
really does implement them: `:` and `;` (`forth-colon` / `forth-semi`).
Without that, a haiku's definitions never start, every name is pushed as
`0.0`, and a long word list walks off the model stack.

The model stack is a cell array. Its overflow check has to compare against
the cell count. Comparing against `4096 cells` (a byte count) let `vpush`
write past `vstk`. That segfault is catchable as an exception and then the
rest of the process is dead, so a gallery run turns into a flood of
failures. Same class of bug on the return stack. An `if` snapshot that is
deeper than `snapcells` aborts instead of writing past the snapshot row.

An unclosed `:` leaves SwiftForth in compile state. `(open)` and
`haiku-cleanup` force interpret state (`forth-[`) so the next haiku is not
compiled into that definition. Each compile clears the `%REDEF` warning
bit (the mask does not stick: `?UNIQUE` calls `/WARNING`) so a deliberate
`: x` redefinition does not print `isn't unique`.

`if`/`else`/`then` still refuse unequal branch depths (`branch stack depth
mismatch`), which is what salon's stack optimizer calls BOGUS. An `if`
with no `then` produces GLSL the driver rejects. Haikus that hit either
case are not kept in `salon/`.

## Design notes that paid off

- **The `[glsl ... glsl]` search-order trick** (mirroring `[x86 ... x86]`) plus a
  custom **recognizer** for literals meant we never wrote a tokenizer, a dictionary,
  or a separate optimizer pass. Forth's own interpreter does the parsing; each haiku
  word emits GLSL and shuffles a compile-time value stack, which *is* the optimizer's
  temp-variable output. Colon definitions are Forth's `:`/`;`, republished into
  the haiku search order (see #15).

- **Unknown token -> `0.0`** (a third recognizer after word lookup) matches the JS
  compiler's `parseFloat -> NaN -> "0.0"` and lets haikus reference undefined names
  (e.g. larson's `position`) as memory slot 0. It also silently hides typos — the
  tradeoff the original made too.

- **`if/else/then` reconciliation** is ported from `stack_optimizer.js`: where the two
  branches leave different expressions in a slot, declare a temp *before* the `if`
  (via `insert-at`, which memmoves the buffer) and assign it at the end of each branch.
  A missing `else` is synthesized so the temp still gets the entry value.

---

## Testing without a human at the keyboard

`build.f`'s `run` loops until the window closes. To verify headlessly, open the window,
render a fixed number of frames, `TakeScreenshot` to a PNG, then `CloseWindow` — e.g.:

```forth
include build.f
s" primrose.forth" set-path
shd 64 erase  u-mem 16 floats erase
WIN WIN z" test" InitWindow
60 SetTargetFPS
reload note-mod
30 0 do set-uniforms scene loop
z" shot.png" TakeScreenshot
CloseWindow bye
```

`TakeScreenshot` writes relative to the working directory, not `/tmp`.
