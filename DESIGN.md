Haiku
-----

This forth library is intended to use ~/forth/raylib.f + SwiftForth to render 
forth haiku's from ~/Code/forth-haiku as native applications.  We want to 
replicate the Forth -> GLSL from ~/Code/forth-haiku in pure Forth and then
use raylib to run the shaders.  We will need to port bits of the WebGL 
functionality integrated in the forth-haiku runtime to raylib (mouse handling,
clock ticks, etc.) but that should largely be straight forward forth code
as raylib has functions for most of that.

Goals:
-----

1.) pure forth implementation of forth-haiku
2.) displays in a native SwiftForth application on Linux
3.) uses GPU acceleration on our AMD Rocm chips.

Plan:
-----

Reference material:
- JS pipeline being replaced: ~/Code/forth-haiku/{forth_compiler,stack_optimizer,
  make_fragment_shader}.js  (COMPLETE_ARCHITECTURE_GUIDE.md documents the stages).
- raylib SwiftForth bindings: ~/forth/raylib.f/linux/raylib.f  (load with `/raylib`).
- Render-loop template: ~/forth/raylib.f/linux/examples/shaders/shaders_hot_reloading.f
  -- it already does LoadShader/SetShaderValue/BeginShaderMode + full-screen
  DrawRectangle + GetFileModTime hot reload.  We mirror it, but feed shader source
  from our own compiler via LoadShaderFromMemory instead of from a .fs file.
- Search-order DSL trick: ~/forth/asm/x86_64.f lines 186-187
      : [x86 x86_64 +order ; immediate
      : x86] x86_64 -order ; immediate
  `package x86_64` builds a wordlist; `[x86` pushes it onto the search order so the
  assembler mnemonics are only in scope between `[x86 ... x86]`.  We reuse this exact
  idea for haikus with a `[glsl ... glsl]` pair (see Phase 1).

Architecture.  Today the browser compiles Forth -> JS -> GLSL on the command line
and ships GLSL over a websocket to a WebGL canvas.  We collapse that into a single
native SwiftForth process: it compiles a haiku to a GLSL fragment-shader string in
pure Forth, hands the string to raylib's LoadShaderFromMemory (the AMD OpenGL driver
does the GPU compile), and draws a full-screen quad under BeginShaderMode.  No node,
no websocket, no browser.

We only need to port the GPU path (Forth -> GLSL).  The CPU/JS path and the
wrap_function/ws_sender stages are dropped.

Phase 1 -- GLSL compiler in pure Forth (haiku.f), driven by a [glsl ... glsl] block.
Instead of a hand-rolled tokenizer + hash dictionary (as the JS does), we reuse
Forth's own interpreter and just change the dictionary search order, exactly like
[x86 ... x86] in the assembler.  The haiku words ARE Forth words living in a `glsl`
wordlist; a haiku is compiled simply by EVALUATEing its text with that wordlist in
front of the search order.  This fuses the forth_compiler and stack_optimizer stages:
each word, when it runs, manipulates a compile-time value stack and emits GLSL.

  1a. The glsl vocabulary (port of forth_compiler.js core_words()).
      package glsl ... define one Forth word per haiku primitive, then
        public
        : [glsl  glsl +order  <start a fresh shader buffer + value stack> ; immediate
        : glsl]  <finalize: top <=4 values -> RGBA, close main>  glsl -order ; immediate
        end-package
      The value stack is a compile-time stack of GLSL expression strings (temp-var
      names).  Each primitive pops operand strings, emits `float tempN = <expr>;`
      into the output buffer, and pushes "tempN".  This is the stack_optimizer's
      temp-variable output produced directly -- no separate optimizer pass.
      Vocabulary (same set as the JS): x y mx my t dt button buttons; dup over 2dup
      drop swap rot -rot; >r r> r@ @ ! (16-cell memory[]); z+ z* (complex);
      = <> < > <= >= + * - / mod pow ** atan2 and or not min max negate
      sin cos tan log exp sqrt floor ceil abs pi random; and if else then.
  1b. Literals via a recognizer (SwiftForth REC-FLOAT/REC-NUMBER/RECOGNIZE, see
      /opt/SwiftForth/src/ide/recognizers.f).  A bare token like `.5` or `10` must
      become a GLSL float string pushed on the value stack, NOT a binary number on
      the Forth data stack.  `[glsl` installs a custom recognizer that, for numeric
      tokens, pushes the normalized literal ("0.5", "10.0" -- append ".0" to ints)
      onto the value stack; `glsl]` restores the previous recognizer.  This is the
      number-handling analog of the +order/-order search-order swap.  Because the
      recognizer stack is extensible, new haiku literal types (hex colors, vec2/vec3
      literals, etc.) can be added later just by pushing another recognizer -- no
      change to the core compiler.  (The kernel recognizer stack has a fixed depth;
      extend it if we exceed it.)
  1c. Colon definitions come for free.  A haiku's `: i 2dup z* log ;` is compiled by
      Forth's own : and ; into a normal word `i` in the glsl wordlist whose runtime
      action runs 2dup z* log -- i.e. inlines their GLSL at each use.  No custom
      handling, and it keeps the JS's "no nested definitions" behavior naturally.
      ( ) and \ comments are already Forth comments, so they also work for free.
  1c'. Convention: haiku/shader code only ever appears inside a compiling word -- a
      named definition (e.g. `: scene1 [glsl ... glsl] ;`) or a `:noname ... ;`
      throwaway for examples/tests.  This is no restriction in practice: raylib
      haikus always need to be wrapped in a callable word anyway (so the render loop
      can (re)build the shader on load / hot reload), so the glsl words always run in
      compiled context.  It also keeps STATE consistent for the recognizer and keeps
      the interpret-mode edge cases out of scope.
  1d. if/else/then do the stack_optimizer's branch reconciliation: `if` opens a GLSL
      `if (...) {`, snapshots the value stack; `else`/`then` emit fixup assignments so
      both branches leave the model congruent.  Keep a BOGUS fallback for
      unbalanced / overflowing (>4) stacks.
  1e. Shader assembly (port make_fragment_shader.js), emitting raylib DESKTOP GLSL,
      not WebGL ES -- the one real porting difference:
        WebGL (old)              raylib desktop (new)
        #version 100 implied     #version 330
        varying vec2 tpos;       in vec2 fragTexCoord;
        gl_FragColor             out vec4 finalColor;
        x -> tpos.x / y -> tpos.y   x -> gl_FragCoord.x/resolution.x  (see note)
      `[glsl` writes the prefix (version, in/out, uniforms, memory[] + helpers
      gsin/gcos/gtan/hasbit/load/store) and opens `void main() {`; `glsl]` emits
      `finalColor = clamp(vec4(r,g,b,a),0.,1.); finalColor.rgb *= finalColor.a; }`.
      Uniforms: time_val, time_delta_val, button_val, mouse_x, mouse_y, memory_val[16].
  Build string-first (reusable buffer + place/append as in example.f) so a haiku can
  be compiled and the GLSL just TYPEd -- fully testable with no GPU/window.

Phase 2 -- native runner (build.f, modeled on shaders_hot_reloading.f).
  - InitWindow 512x512; SetTargetFPS 60.
  - Compile a haiku to GLSL: wrap its text in a throwaway definition
    `:noname [glsl <haiku source> glsl] ;` (so the glsl words run in compiled
    context, per 1c'), EVALUATE that to get an xt, then EXECUTE the xt to fill the
    shader buffer; LoadShaderFromMemory with a null vertex shader (raylib supplies
    its default full-screen VS).
  - Cache GetShaderLocation for each uniform once per (re)load.
  - Each frame: SetShaderValue time_val (GetTime), time_delta_val (GetFrameTime),
    mouse_x/mouse_y (GetMousePosition, normalize to 0..1, flip Y), button_val
    (IsMouseButtonDown bitmask), memory_val (16-float array); then BeginShaderMode /
    full-screen DrawRectangle (0 0 512 512 WHITE) / EndShaderMode inside
    BeginDrawing/EndDrawing.
  - Guard LoadShaderFromMemory: if the GPU compile fails raylib returns the default
    shader id (rlGetShaderIdDefault) -- detect that, keep running the last good
    shader, and print the error, exactly as the hot-reload example does.

Phase 3 -- live editing (hot reload).
  Port the GetFileModTime watch loop: when the haiku file's mtime changes, recompile
  to GLSL and LoadShaderFromMemory again.  This replaces file_watcher.js + the
  websocket, giving the same edit-and-watch workflow the browser had, natively.

Phase 4 -- parity + polish.
  - Validate against the existing haikus: primrose.forth, larson.forth, test.forth
    (copy into this repo) should render the same as the WebGL renderer.
  - Port the audio/sample words (sample, bwsample, audio) only if we wire up a
    texture/audio source; stub them (as the JS does) otherwise.
  - Package turnkey like hello.f: `' main 'MAIN ! PROGRAM haiku bye` to emit a
    standalone binary.

Status (implemented, working on GPU):
  - haiku.f  -- the [glsl..glsl] compiler (recognizer + search-order trick,
    all core words, if/else/then with branch reconciliation, state-aware literal
    recognizer so literals work inside colon defs, and a comment/newline strip
    pass so colon definitions can span multiple source lines).  compile-haiku.
  - build.f   -- raylib runner: LoadShaderFromMemory, per-frame uniforms
    (`time_val` is local seconds since midnight; `random` is the salon seed
    hash), full-screen draw, GetFileModTime hot reload, quit on Esc/Q.  A
    directory plays every `*.forth` in catalog order as a slideshow.
    `--samples` writes a PNG for each haiku that does not have one yet.
    Also downloads and runs haikus from the web via libcurl (../curl.f).
    Builds a turnkey binary (` ' main 'main !  PROGRAM haiku  bye `):
        ./haiku primrose.forth
        ./haiku salon                 (slideshow)
        ./haiku --samples salon
        ./haiku https://host/raw/some.forth      (any raw-text haiku URL)
    Interactive:  sf64 build.f ... but note build.f now ends by building the
    binary; comment that line out to poke at words from the prompt.
  Rendered on the GPU: primrose (fractal), larson (scanner w/ memory+branches),
  and Forth Salon haikus in salon/ -- minimal, lightdrop, candy, SPACE INVADERS,
  fingers/eyes (spirals), torus (3D wireframe, complex z*), planet (ship over
  landscape), amiga (Boing Ball), kolovrat (centered sun).

  Redefinition note: haikus often remap coordinates by redefining a primitive
  (`: x x .5 - ;`).  Each haiku compiles into its own fresh wordlist placed
  BEFORE glsl in the search order, so the redefinition wins (Forth Salon
  semantics) instead of glsl's x permanently shadowing it (which rendered such
  haikus in one quadrant).  See gotcha.md #13.

  Web extractor: run-url pulls the haiku out of a Forth Salon haiku-view page's
  hidden <textarea> and unescapes HTML entities (&gt; &lt; &amp; ...); a raw
  .forth URL (no textarea) passes through unchanged.  So both work:
      ./haiku https://forthsalon.appspot.com/haiku-view/<id>
      ./haiku https://host/raw/some.forth

  Coordinate note: raylib's DrawRectangle feeds a CONSTANT fragTexCoord (the
  shapes-atlas texel), not a 0..1 sweep, so x/y map to gl_FragCoord/resolution
  instead -- a `resolution` vec2 uniform is set each frame to the window size.
  gl_FragCoord.y is 0 at the bottom, matching the old WebGL tpos orientation.

  Web run (libcurl): a memory-write CALLBACK: appends the response body into a
  buffer (args via _PARAM_n), which is saved to a temp file and run.  run-url
  needs RAW haiku text; Forth Salon's haiku-view pages are HTML, so copy their
  source into a file (see salon/) or host a raw version.

  Remaining limitations: `sample`, `bwsample`, and `audio` are still stubs
  (no texture or audio source). Unknown tokens become 0.0 (matches the JS
  compiler). A wide Forth Salon canvas stretches the longer side past 1;
  this runner uses square windows, so `x` and `y` stay 0..1. `t` is local
  seconds since midnight and `random` is the salon hash (gotcha.md #14).
  `dt` is the frame delta and does not go negative at midnight.
  An `if`/`else` whose branches leave different stack depths, or an
  `if` with no `then`, is rejected. Haikus that hit that, call `audio`,
  or render as a solid color are not in `salon/`.
  salon/ is the public gallery with those left out; salon/catalog.tsv is
  the index (file, author, page, word usage). 2686 pages, 2499 programs.

Open questions / risks:
  - Recognizer plumbing: confirm the SwiftForth recognizer API (recognizers.f:
    REC-FLOAT/REC-NUMBER/RECOGNIZE) can be swapped in/out cleanly inside [glsl/glsl].
    Fallback if it is fiddly: keep the search-order trick for words but read the
    haiku with a tiny PARSE-NAME loop that tries `glsl SEARCH-WORDLIST` first and
    treats the rest as float literals -- still no hand-rolled hash dictionary.
  - EVALUATE errors: a malformed haiku throws inside EVALUATE; CATCH it, report, and
    keep the last good shader (same resilience as the LoadShaderFromMemory guard).
  - GLSL version: confirm the AMD driver accepts `#version 330`; raylib's default
    shaders already use 330 on desktop, so this should match.
  - raylib passes Shader as a 16-byte struct by value (FFI "{16}") and LoadShader*
    returns it into a buffer via `drop` in these bindings -- follow the example's
    `CREATE shd 32 ALLOT ... shd ... LoadShaderFromMemory drop` idiom exactly.
  - "GPU acceleration on ROCm chips" here means the AMD GPU via OpenGL (raylib/GL),
    not a ROCm compute kernel -- the shader runs through the normal GL pipeline.
