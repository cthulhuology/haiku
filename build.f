\ build.f
\ -------
\ Native Forth-Haiku runner.  Compiles a haiku to GLSL with haiku.f and
\ renders it full-screen through raylib (GPU), with hot reload on edit.
\ Loading this file builds the ./haiku binary (PROGRAM haiku, see bottom).
\
\ Build:     make      (or:  sf64 build.f )
\ Run:       ./haiku <file.forth | http-url>

empty
only forth also definitions

\ Dependencies are resolved by the `need` package manager (curl.f/pkg.f):
\ a local checkout in ~/forth wins, otherwise the file is fetched from
\ github.  Build from anywhere:  make   (or:  sf64 build.f )
[defined] need 0= [if]
   $HOME zcount pad zplace  s" /forth/curl.f/pkg.f" pad zappend  pad zcount included
[then]
need cthulhuology/raylib.f/linux/raylib.f
/raylib
need cthulhuology/haiku/haiku.f
need cthulhuology/curl.f/curl.f

512 constant WIN
800 constant SHOW                       \ slideshow window (square, like the salon)
8e fconstant DWELL0                     \ seconds each haiku stays up

create shd 64 allot                     \ Shader struct (16 bytes used)
65536 constant srcmax
create src srcmax allot                 \ haiku source
create haiku-path 512 allot             \ z-string path
2variable hpath                         \ (addr,len) of path
variable last-mod

\ uniform scratch (32-bit floats)
create u-time 4 allot
create u-dt   4 allot
create u-mx   4 allot
create u-my   4 allot
create u-btn  4 allot
create u-res  2 floats allot            \ resolution (vec2)
create u-mem  16 floats allot           \ memory_val[16]

variable t-loc  variable dt-loc  variable mx-loc
variable my-loc variable btn-loc variable mem-loc variable res-loc

: set-path ( a u -- )
   dup >r
   haiku-path swap move                 \ copy chars
   0 haiku-path r@ + c!                 \ NUL terminate
   haiku-path r> hpath 2! ;

: slurp ( -- a u )
   hpath 2@ r/o open-file throw >r
   src srcmax r@ read-file throw
   r> close-file throw  src swap ;

\ Forth Salon time is local seconds since midnight, with a fractional
\ second.  raylib GetTime is seconds since InitWindow; dt stays GetFrameTime
\ (the frame delta), which matches the salon except across midnight.
\ gettimeofday is already imported by the SwiftForth image.  localtime is
\ not, and the salon clock is local time, not @TIME (UTC).
LIBRARY libc.so.6
FUNCTION: localtime ( a -- a )
create tv 16 allot                      \ timeval: time_t sec, suseconds_t usec
: seconds-today ( F: -- r )
   tv 0 gettimeofday drop
   tv localtime >r                      \ tm: sec@0 min@4 hour@8
   r@ 8 + l@ s>f 3600e f*
   r@ 4 + l@ s>f 60e f* f+
   r@ l@ s>f f+
   r> drop
   tv 8 + @ s>f 1000000e f/ f+ ;

: build ( -- flag )                     \ compile haiku; true on success
   slurp ['] compile-haiku catch if 2drop haiku-cleanup false exit then
   true ;

: locate-uniforms ( -- )
   shd z" time_val"       GetShaderLocation t-loc !
   shd z" time_delta_val" GetShaderLocation dt-loc !
   shd z" mouse_x"        GetShaderLocation mx-loc !
   shd z" mouse_y"        GetShaderLocation my-loc !
   shd z" button_val"     GetShaderLocation btn-loc !
   shd z" resolution"     GetShaderLocation res-loc !
   shd z" memory_val"     GetShaderLocation mem-loc ! ;

: reload ( -- )
   shd IsShaderValid if shd UnloadShader then
   build if
      shd 0 shaderz LoadShaderFromMemory drop
      locate-uniforms
      ." haiku loaded: " hpath 2@ type cr
   else
      shd 64 erase
      ." haiku compile failed" cr
   then ;

: set-uniforms ( -- )
   seconds-today                 u-time sf!
   GetFrameTime                  u-dt   sf!
   GetMouseX s>f GetScreenWidth  s>f f/      u-mx sf!
   GetMouseY s>f GetScreenHeight s>f f/  1e fswap f-  u-my sf!   \ 1 - y/h
   MOUSE_BUTTON_LEFT IsMouseButtonDown s>f  u-btn sf!
   GetScreenWidth s>f u-res sf!  GetScreenHeight s>f u-res 4 + sf!
   shd IsShaderValid 0= if exit then
   shd t-loc   @ u-time SHADER_UNIFORM_FLOAT SetShaderValue
   shd dt-loc  @ u-dt   SHADER_UNIFORM_FLOAT SetShaderValue
   shd mx-loc  @ u-mx   SHADER_UNIFORM_FLOAT SetShaderValue
   shd my-loc  @ u-my   SHADER_UNIFORM_FLOAT SetShaderValue
   shd btn-loc @ u-btn  SHADER_UNIFORM_FLOAT SetShaderValue
   shd res-loc @ u-res  SHADER_UNIFORM_VEC2  SetShaderValue
   shd mem-loc @ u-mem  SHADER_UNIFORM_FLOAT 16 SetShaderValueV ;

: scene ( -- )
   BeginDrawing
      BLACK ClearBackground
      shd IsShaderValid if
         shd BeginShaderMode
            0 0 GetScreenWidth GetScreenHeight WHITE DrawRectangle
         EndShaderMode
      then
   EndDrawing ;

: changed? ( -- flag ) haiku-path GetFileModTime  last-mod @  <> ;
: note-mod ( -- )      haiku-path GetFileModTime  last-mod ! ;

\ Quit on window close, Esc, or Q.  (raylib FFI booleans only set the low
\ nibble, so mask the key tests.)
: quit? ( -- flag )
   WindowShouldClose
   KEY_ESCAPE IsKeyPressed 1 and  or
   KEY_Q      IsKeyPressed 1 and  or ;

: run ( a u -- )                        \ a u = haiku filename
   set-path
   shd 64 erase  u-mem 16 floats erase
   WIN WIN z" forth haiku" InitWindow
   60 SetTargetFPS
   reload  note-mod
   begin
      changed? if reload note-mod then
      set-uniforms  scene
   quit? until
   shd IsShaderValid if shd UnloadShader then
   CloseWindow ;

\ ---------------------------------------------------------------------
\ Download a haiku from the web (via libcurl) and run it.
\ ---------------------------------------------------------------------

create dlbuf 1000000 allot              \ response body
variable dllen
: (dl-cb) ( -- n )                      \ libcurl write callback (args via _PARAM_n)
   _PARAM_1 _PARAM_2 *  >r              \ n = size * nmemb ; R: n
   _PARAM_0  dlbuf dllen @ +  r@ move   \ append ptr -> dlbuf
   r@ dllen +!  r> ;
' (dl-cb) 0 CALLBACK: dl-cb
0 value dl-cl

: fetch ( zurl -- )                     \ download URL body into dlbuf
   0 dllen !
   curl_easy_init to dl-cl
   dl-cl CURLOPT_URL rot curl_easy_setopt drop
   dl-cl CURLOPT_NOPROGRESS 1 curl_easy_setopt drop
   dl-cl CURLOPT_FOLLOWLOCATION 1 curl_easy_setopt drop
   dl-cl CURLOPT_WRITEFUNCTION dl-cb curl_easy_setopt drop
   dl-cl curl_easy_perform drop
   dl-cl curl_easy_cleanup ;
\ Forth Salon haiku-view pages hide the source in a <textarea> with HTML
\ entities escaped.  Pull it out and unescape; a raw .forth URL (no textarea)
\ passes through unchanged.
create src2 1000000 allot
variable s2len
: s2+ ( ch -- ) src2 s2len @ + c!  1 s2len +! ;
: starts? ( a u pa pu -- flag )         \ does (a,u) begin with (pa,pu)?
   2>r  drop  r@  2r>  compare 0= ;
: decode ( a u -- )                     \ append to src2, resolving & entities
   begin dup while
      over c@ [char] & <> if
         over c@ s2+  1 /string
      else
         2dup s" &gt;"   starts? if  [char] > s2+ 4 /string else
         2dup s" &lt;"   starts? if  [char] < s2+ 4 /string else
         2dup s" &amp;"  starts? if  [char] & s2+ 5 /string else
         2dup s" &quot;" starts? if  [char] " s2+ 6 /string else
         2dup s" &#39;"  starts? if  [char] ' s2+ 5 /string else
                                      [char] & s2+ 1 /string
         then then then then then
      then
   repeat 2drop ;
: extract ( a u -- a2 u2 )              \ HTML -> haiku source
   s" <textarea" search 0= if exit then           \ no textarea: raw source
   s" >" search 0= if exit then  1 /string         \ skip to after the tag
   2dup s" </textarea>" search 0= if 2drop exit then
   nip -                                           \ ( content-addr content-len )
   0 s2len !  decode  src2 s2len @ ;

: run-mem ( a u -- )                    \ compile haiku source from memory and run
   2>r
   shd 64 erase  u-mem 16 floats erase
   WIN WIN z" forth haiku" InitWindow
   60 SetTargetFPS
   2r> ['] compile-haiku catch if
      drop  shd 64 erase  ." haiku compile failed" cr
   else
      shd 0 shaderz LoadShaderFromMemory drop  locate-uniforms
      ." haiku loaded from url" cr
   then
   begin  set-uniforms  scene  quit? until
   shd IsShaderValid if shd UnloadShader then
   CloseWindow ;
: run-url ( zurl -- )
   fetch  dlbuf dllen @ extract  run-mem ;

\ ---------------------------------------------------------------------
\ Salon slideshow.  A directory of *.forth plays in catalog rank order,
\ each one for DWELL seconds, then the next.  Like a screen saver.
\   right / n   next        left / p   previous
\   space       pause       f11        fullscreen
\   esc / q     quit
\ `--samples <dir>` writes salon/samples/<name>.png for haikus that
\ don't have a still yet.
\ ---------------------------------------------------------------------

4096 constant show-max
create show-a show-max cells allot
create show-u show-max cells allot
variable show-n
variable show-i
create namepool 524288 allot
variable np
2variable show-dir

create pbuf 1024 allot
variable plen
: p-set ( a u -- )
   dup 1023 u> abort" path too long"
   dup plen !  pbuf swap move ;
: p-add ( a u -- )
   dup plen @ + 1023 u> abort" path too long"
   pbuf plen @ +  swap  dup plen +!  move ;
: p-slash ( -- )
   plen @ 0= if exit then
   pbuf plen @ 1- + c@ [char] / = if exit then
   s" /" p-add ;
: path-z ( -- a )  0 pbuf plen @ + c!  pbuf ;

\ Last path component.  Scans from the end so the rightmost slash wins.
: basename ( a u -- a2 u2 )
   dup 0 ?do
      2dup i - 1- + c@ [char] / = if
         2dup i - +  i               ( a u addr len )
         rot drop rot drop        \ nip drops the wrong cell
         unloop exit
      then
   loop ;

: show-has? ( a u -- flag )
   basename
   show-n @ 0 ?do
      2dup
      i cells show-a + @  i cells show-u + @ basename
      compare 0= if 2drop unloop true exit then
   loop  2drop false ;

: np-copy ( a u -- a2 u2 )
   dup np @ + 524288 u> abort" playlist overflow"
   namepool np @ +  swap          ( src dest u )
   >r  2dup r@ move  r>           ( src dest u )
   nip nip                        ( u )
   namepool np @ +  swap          ( addr u )
   dup np +! ;

: keep-path ( a u -- )
   show-n @ show-max >= if 2drop ." playlist full" cr exit then
   np-copy
   show-n @ cells show-u + !
   show-n @ cells show-a + !
   1 show-n +! ;

: consider ( na nu -- )
   dup 0= if 2drop exit then
   show-dir 2@ p-set p-slash
   p-add
   path-z FileExists 1 and 0= if exit then
   pbuf plen @ show-has? if exit then
   pbuf plen @ keep-path ;

: field-end ( a -- a2 )
   begin dup c@ dup 9 <> over 10 <> and over 13 <> and over 0<> and
   while drop 1+ repeat drop ;
: take-field ( a -- addr len next )
   dup field-end               ( a end )
   2dup swap -  swap           ( a len end )
   dup c@ 9 = if 1+ then ;
: next-line ( a -- a2 )
   begin dup c@ dup 0= if drop exit then
      10 = if 1+ exit then  1+
   again ;

0 value cat-text
: load-catalog ( -- )
   show-dir 2@ p-set p-slash s" catalog.tsv" p-add
   path-z FileExists 1 and 0= if exit then
   path-z LoadFileText to cat-text
   cat-text 0= if exit then
   cat-text next-line                 \ header
   begin dup c@ while
      dup c@ 10 = over c@ 13 = or if 1+ else
         take-field nip nip           \ drop the rank; keep the next field
         take-field >r                ( name-a name-u )
         consider
         r> next-line
      then
   repeat drop
   cat-text UnloadFileText  0 to cat-text ;

create dlist 32 allot
: add-extras ( -- )
   show-dir 2@ p-set path-z
   dlist swap LoadDirectoryFiles drop
   dlist filePathList_count l@ 0 ?do
      i cells dlist filePathList_paths @ + @ >r
      r@ z" .forth" IsFileExtension 1 and if
         r@ zcount show-has? 0= if r@ zcount keep-path then
      then
      r> drop
   loop
   dlist UnloadDirectoryFiles ;

: fill-playlist ( a u -- )
   show-dir 2!  0 show-n !  0 np !
   load-catalog          \ rank order
   add-extras ;          \ files saved after the catalog was written

create mark 4 allot
create dwell 4 allot
variable paused
: reset-mark ( -- ) GetTime mark sf! ;
: elapsed ( F: -- r ) GetTime mark sf@ f- ;
: skip? ( -- flag ) paused @ if false exit then  elapsed dwell sf@ f> ;

: load-current ( -- )
   show-i @ cells show-a + @
   show-i @ cells show-u + @
   set-path
   u-mem 16 floats erase
   reload  note-mod
   haiku-path GetFileName SetWindowTitle
   show-i @ 1+ . ." / " show-n @ . space
   haiku-path GetFileName zcount type cr
   reset-mark ;

: bump ( n -- )
   show-i @ +  show-n @ mod
   dup 0< if show-n @ + then
   show-i !  load-current ;

: show-keys ( -- )
   KEY_RIGHT IsKeyPressed 1 and  KEY_N IsKeyPressed 1 and or if 1 bump then
   KEY_LEFT  IsKeyPressed 1 and  KEY_P IsKeyPressed 1 and or if -1 bump then
   KEY_SPACE IsKeyPressed 1 and if paused @ 0= paused ! reset-mark then
   KEY_F11   IsKeyPressed 1 and if ToggleFullscreen then ;

: slideshow ( a u -- )
   fill-playlist
   show-n @ 0= if ." no haikus in " show-dir 2@ type cr exit then
   ." salon: " show-n @ . ." haikus, " dwell sf@ f. ." sec each" cr
   shd 64 erase  u-mem 16 floats erase
   SHOW SHOW z" forth salon" InitWindow
   60 SetTargetFPS
   0 paused !  0 show-i !  load-current
   begin
      show-keys
      changed? if reload note-mod then
      skip? if 1 bump then
      set-uniforms scene
   quit? until
   shd IsShaderValid if shd UnloadShader then
   CloseWindow ;

\ Still frames for haikus that don't have salon/samples/<name>.png yet.
create pngbuf 1024 allot
create basebuf 256 allot
create shot 32 allot                    \ Image (24 bytes)
variable baselen
variable made  variable missed  variable failed
: sample-png ( -- flag )               \ png path in pngbuf; true if it is missing
   haiku-path GetDirectoryPath zcount p-set
   haiku-path GetFileNameWithoutExt zcount
   dup 255 u> abort" name too long"
   dup baselen !  basebuf swap move    \ raylib reuses that static buffer
   p-slash s" samples" p-add
   path-z MakeDirectory drop
   p-slash  basebuf baselen @ p-add  s" .png" p-add
   0 pbuf plen @ + c!
   pbuf pngbuf plen @ 1+ move
   pngbuf FileExists 1 and 0= ;

: sample-one ( -- )
   sample-png 0= if 1 missed +! exit then
   u-mem 16 floats erase
   reload
   shd IsShaderValid if
      2 0 do set-uniforms scene loop
      shot LoadImageFromScreen drop
      shot pngbuf ExportImage drop
      shot UnloadImage
      1 made +!
   else
      1 failed +!
      ." skip (compile failed) " haiku-path GetFileName zcount type cr
   then ;

: make-samples ( a u -- )
   fill-playlist
   show-n @ 0= if ." no haikus in " show-dir 2@ type cr exit then
   0 made !  0 missed !  0 failed !
   shd 64 erase  u-mem 16 floats erase
   128 SetConfigFlags                          \ FLAG_WINDOW_HIDDEN
   WIN WIN z" haiku samples" InitWindow
   0 SetTargetFPS
   ." sampling " show-n @ . ." haikus" cr
   show-n @ 0 ?do
      i show-i !
      i cells show-a + @  i cells show-u + @ set-path
      sample-one
      i 50 mod 49 = if
         i 1+ . ." / " show-n @ . ."  written " made @ . cr
      then
   loop
   shd IsShaderValid if shd UnloadShader then
   CloseWindow
   ." samples written " made @ . ."  already there " missed @ .
   ."  failed " failed @ . cr ;

\ Turnkey entry: a file, a URL, or a directory (slideshow).
: url? ( a u -- flag ) s" ://" search nip nip ;
: dir? ( a u -- flag ) drop DirectoryExists 1 and ;
: usage ( -- )
   ." usage: haiku <file.forth | http-url | directory> [seconds]" cr
   ."        haiku --samples [directory]" cr ;
: set-dwell ( a u -- )
   >float if dwell sf! else ." dwell is not a number" cr bye then ;
: main ( -- )
   DWELL0 dwell sf!
   argc 2 < if usage bye then
   1 argv 2dup s" --samples" compare 0= if
      2drop
      argc 3 < if s" salon" else 2 argv then make-samples bye
   then
   2drop
   1 argv 2dup s" --show" compare 0= if
      2drop
      argc 3 < if s" salon" else 2 argv then
      argc 4 >= if 3 argv set-dwell then
      slideshow bye
   then
   2drop
   argc 3 >= if 2 argv set-dwell then
   1 argv 2dup url? if drop run-url else
             2dup dir? if slideshow else run then then
   bye ;

' main 'main !  PROGRAM haiku  bye     \ uncomment to build a binary
