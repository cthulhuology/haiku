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

create shd 64 allot                     \ Shader struct (16 bytes used)
create src 8192 allot                   \ haiku source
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
   src 8192 r@ read-file throw
   r> close-file throw  src swap ;

: build ( -- flag )                     \ compile haiku; true on success
   slurp ['] compile-haiku catch if drop false exit then  true ;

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
   GetTime                       u-time sf!
   GetFrameTime                  u-dt   sf!
   GetMouseX s>f WIN s>f f/      u-mx   sf!
   GetMouseY s>f WIN s>f f/  1e fswap f-  u-my sf!   \ 1 - y/h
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
            0 0 WIN WIN WHITE DrawRectangle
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

\ Turnkey entry: first argument is a haiku file path or an http(s) URL.
: url? ( a u -- flag ) s" ://" search nip nip ;   \ has a scheme -> URL
: main ( -- )
   argc 2 < if ." usage: haiku <file.forth | http-url>" cr bye then
   1 argv 2dup url? if drop run-url else run then  bye ;

' main 'main !  PROGRAM haiku  bye     \ uncomment to build a binary
