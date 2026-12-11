\ haiku.f
\ -------
\ Pure-Forth Forth-Haiku -> GLSL compiler.
\
\ A haiku is compiled by changing the dictionary search order and the
\ number recognizer, exactly like [x86 ... x86] in ~/forth/asm/x86_64.f:
\
\     [glsl  <haiku source>  glsl]
\
\ Inside the block the haiku primitives (x y + z* dup if ...) are real
\ Forth words in the `glsl` wordlist, and numeric tokens are turned into
\ GLSL float literals by a custom recognizer.  Running them emits a GLSL
\ 330 fragment shader (raylib desktop flavour) into `shader`.
\
\ See README for the full design.  Replaces forth_compiler.js +
\ stack_optimizer.js + make_fragment_shader.js from ~/Code/forth-haiku.

package glsl

\ ---------------------------------------------------------------------
\ Output buffer (the GLSL text) + string pool + model stacks.
\ All private to the package; exposed through shader@ below.
\ ---------------------------------------------------------------------

65536 constant shmax
create shader shmax allot
variable shlen
: sh-reset ( -- ) 0 shlen ! ;
: g, ( a u -- )                       \ append bytes to shader
   dup shlen @ + shmax u> abort" shader overflow"
   shader shlen @ + swap dup >r move  r> shlen +! ;
create (nl) 10 c,
: nl ( -- ) (nl) 1 g, ;

65536 constant poolmax
create pool poolmax allot
variable plen
: intern ( a u -- a' u )              \ copy string into persistent pool
   dup plen @ + poolmax u> abort" string pool overflow"
   pool plen @ +  dup >r  swap dup >r  move
   r> dup plen +!  r> swap ;

\ Cell count, not a byte count.  `4096 cells` is 8x too big on 64-bit
\ and the old check let vpush run off the end of vstk (a segfault that
\ then poisons every later compile in the process).
4096 constant vcells
create vstk vcells cells allot        \ data-stack model: entries of (addr len)
variable vsp                          \ cell index
: vdepth ( -- n ) vsp @ 2/ ;
: vpush ( a u -- ) vsp @ vcells 2 - u> abort" value stack overflow"
   intern  vsp @ cells vstk + 2!  2 vsp +! ;
\ An empty model stack pops 0.0.  Salon does the same with a JS pop of
\ `undefined`, and plenty of haikus start with a bare `audio` or `drop`.
: vpop ( -- a u )
   vsp @ 0= if s" 0.0" exit then
   -2 vsp +!  vsp @ cells vstk + 2@ ;

1024 constant rcells
create rstk rcells cells allot        \ return-stack model
variable rsp
: rpush ( a u -- ) rsp @ rcells 2 - u> abort" return stack overflow"
   rsp @ cells rstk + 2!  2 rsp +! ;
: rpop ( -- a u )
   rsp @ 0= if s" 0.0" exit then
   -2 rsp +!  rsp @ cells rstk + 2@ ;

\ ---------------------------------------------------------------------
\ Temp-variable generation.
\ ---------------------------------------------------------------------

variable #tmp
create tmpbuf 32 allot
: newtmp ( -- a u )                   \ "t<n>" interned
   [char] t tmpbuf c!
   #tmp @ 1 #tmp +!
   s>d <# #s #>                       ( caddr ulen )
   tmpbuf char+ swap dup >r move      ( R: ulen )
   tmpbuf r> 1+  intern ;

\ scratch 2-vars so primitive bodies never touch the Forth data stack
\ in a way that would collide with shadowed words.
2variable sa  2variable sb  2variable sc  2variable vt  2variable vop
2variable zw1 2variable zw2 2variable zw3 2variable zw4

\ Helpers for the public words below: `glsl` stays in the search order
\ for the whole package, so [glsl / glsl] / accessors would otherwise pick
\ up the haiku `!` and `@` (store/load) instead of Forth's.  These capture
\ the Forth meanings now, before those primitives are defined.
variable saved-rec
variable cdepth                        \ control-flow nesting (used by if/else/then)
: new-shader ( -- ) 0 shlen !  0 vsp !  0 rsp !  0 plen !  0 #tmp !  0 cdepth ! ;
: save-rec ( -- ) action-of rec-forth saved-rec ! ;
: rest-rec ( -- ) saved-rec @ is rec-forth ;
\ ?UNIQUE calls /WARNING, which turns the warning mask back on, so clearing
\ the mask does not stick.  Clear the %REDEF bit in the bitmap instead.
\ Haikus redefine x and y on purpose.
variable saved-bitmap
: quiet-redef ( -- )
   warning cell+ @  saved-bitmap !
   warning cell+ @  %redef invert and  warning cell+ ! ;
: restore-redef ( -- )
   saved-bitmap @  warning cell+ ! ;

\ Each haiku gets a FRESH wordlist searched BEFORE glsl, and its colon
\ definitions compile into it.  That makes `: x x 4 * ;` actually redefine x
\ (the body's x still binds to the primitive, since the new x is smudged
\ until `;`) -- Forth Salon's "latest definition wins", which plain glsl
\ +order does not give (glsl would always shadow the haiku's x).  Fresh per
\ haiku so redefinitions don't leak between haikus.  (Forth !/@ captured here
\ before the primitives shadow them.)
variable hwl  variable saved-cur
\ Forth stays out of the search order while a haiku runs.  Otherwise a
\ token like `i`, `j`, `time` or `begin` executes the SwiftForth word
\ instead of becoming 0.0 the way the salon compiler does.
32 constant order-max
create order-save order-max cells allot
variable order-n
: save-order ( -- )
   get-order dup order-max > abort" search order too deep"
   dup order-n !
   0 ?do order-save i cells + ! loop ;
: restore-order ( -- )
   order-n @ 0= if exit then
   order-n @ 0 ?do
      order-save order-n @ i - 1- cells + @
   loop
   order-n @ set-order
   0 order-n ! ;
: open-order ( -- )
   save-order
   get-current saved-cur !
   wordlist hwl !
   glsl hwl @ 2 set-order              \ search hwl, then glsl
   hwl @ set-current ;                 \ haiku defs land in hwl
: close-order ( -- )
   saved-cur @ set-current
   restore-order ;
: shlen@ ( -- u ) shlen @ ;
: shader-end ( -- a ) shader shlen @ + ;   \ Forth + (before it is shadowed)

\ ---------------------------------------------------------------------
\ Emission helpers (binary op, comparison, logic, unary fn, binary fn).
\ Each declares  float t<n> = <expr>;  and pushes t<n>.
\ ---------------------------------------------------------------------

: head ( -- )  s" float " g, vt 2@ g, s"  = " g, ;   \ "float tN = "
: tail ( -- )  s" ;" g, nl  vt 2@ vpush ;            \ ";" + push result

: 2op ( opa opu -- )                  \ ( a op b )
   vop 2!  vpop sb 2!  vpop sa 2!  newtmp vt 2!
   head  s" (" g, sa 2@ g, s"  " g, vop 2@ g, s"  " g, sb 2@ g, s" )" g,  tail ;

: 2cmp ( opa opu -- )                 \ ( (a op b)?1.0:0.0 )
   vop 2!  vpop sb 2!  vpop sa 2!  newtmp vt 2!
   head  s" ((" g, sa 2@ g, s"  " g, vop 2@ g, s"  " g, sb 2@ g, s" )?1.0:0.0)" g,  tail ;

: 2logic ( opa opu -- )               \ ( (a!=0 OP b!=0)?1.0:0.0 )
   vop 2!  vpop sb 2!  vpop sa 2!  newtmp vt 2!
   head  s" ((" g, sa 2@ g, s" !=0.0 " g, vop 2@ g, s"  " g, sb 2@ g, s" !=0.0)?1.0:0.0)" g,  tail ;

: 1fn ( na nu -- )                    \ NAME(a)
   vop 2!  vpop sa 2!  newtmp vt 2!
   head  vop 2@ g, s" (" g, sa 2@ g, s" )" g,  tail ;

: 1fnabs ( na nu -- )                 \ NAME(abs(a))
   vop 2!  vpop sa 2!  newtmp vt 2!
   head  vop 2@ g, s" (abs(" g, sa 2@ g, s" ))" g,  tail ;

: 2fn ( na nu -- )                    \ NAME(a, b)
   vop 2!  vpop sb 2!  vpop sa 2!  newtmp vt 2!
   head  vop 2@ g, s" (" g, sa 2@ g, s" , " g, sb 2@ g, s" )" g,  tail ;

\ ---------------------------------------------------------------------
\ Numeric-literal recognizer.  Numeric tokens become GLSL float strings
\ pushed on the model stack; everything else falls through to REC-NAME.
\ (These use Forth = < > etc. and MUST precede the shadowing primitives.)
\ ---------------------------------------------------------------------

create litbuf 64 allot
: has-dot? ( a u -- flag )            \ true if token already float-ish
   bounds ?do
      i c@ >r
      r@ [char] . =  r@ [char] e =  or  r> [char] E =  or
      if unloop true exit then
   loop false ;
: int>lit ( a u -- a2 u2 )            \ integer token -> "<n>.0"
   litbuf swap dup >r move
   litbuf r@ +  s" .0" rot swap move
   litbuf r> 2 + ;
\ Normalise a numeric token to a GLSL float string in the stable litbuf.
\ Must NOT return the caller's transient WORD buffer: inside a colon def the
\ translator's SLITERAL copies to HERE and would clobber an aliasing source.
: norm-lit ( a u -- a' u' )
   2dup has-dot? 0= if int>lit exit then      \ integer -> "<n>.0" (in litbuf)
   litbuf swap dup >r move  litbuf r> ;        \ decimal -> copy into litbuf
: numeric? ( a u -- flag )  >float dup if fdrop then ;

\ The recognizer leaves the literal string (a u); the translator pushes it
\ onto the value stack.  Doing this via the translator (not the recognizer
\ body) makes it state-aware: interpreting the body pushes now, but inside a
\ `: name ... ;` colon definition the push is COMPILED, so it happens when the
\ word runs -- which is what lets literals appear inside colon defs.
: glsl-lit-i ( a u -- ) vpush ;                       \ interpret: push now
: glsl-lit-c ( a u -- ) postpone sliteral postpone vpush ;  \ compile: push at run time
' glsl-lit-i ' glsl-lit-c ' glsl-lit-c translate: translate-glsl

: glsl-rec ( a u -- a' u' tt | tt )
   2dup numeric? if  norm-lit  translate-glsl
   else  2drop  translate-none  then ;

\ Fallback: an unknown token becomes the literal 0.0, matching the JS
\ compiler (parseFloat -> NaN -> "0.0").  Lets haikus reference undefined
\ names (e.g. larson's `position`) as memory slot 0.
: glsl-unknown ( a u -- a' u' tt )  2drop  s" 0.0"  translate-glsl ;

\ Search order inside [glsl..glsl]: numbers, then real words, then 0.0.
' glsl-unknown ' rec-name ' glsl-rec 3 rec-sequence: glsl-recs

\ ---------------------------------------------------------------------
\ Shader prologue / epilogue.  (finalize uses Forth = < and MUST precede
\ the comparison primitives below.)
\ ---------------------------------------------------------------------

: prefix ( -- )
   s" #version 330" g, nl
   s" in vec2 fragTexCoord;" g, nl
   s" out vec4 finalColor;" g, nl
   s" uniform float time_val, time_delta_val, button_val, mouse_x, mouse_y;" g, nl
   s" uniform vec2 resolution;" g, nl
   s" uniform float memory_val[16];" g, nl
   s" float memory[16];" g, nl
   s" float gsin(float v){return sin(mod(v,6.283185307));}" g, nl
   s" float gcos(float v){return cos(mod(v,6.283185307));}" g, nl
   s" float gtan(float v){return tan(mod(v,6.283185307));}" g, nl
   s" float hasbit(float v,float b){b=floor(b);return mod(v,pow(2.0,b+1.0))>=pow(2.0,b)?1.0:0.0;}" g, nl
   s" float load(float a){int ai=int(mod(floor(a),16.0));for(int i=0;i<16;++i){if(i==ai)return memory[i];}return 0.0;}" g, nl
   s" void store(float v,float a){int ai=int(mod(floor(a),16.0));for(int i=0;i<16;++i){if(i==ai)memory[i]=v;}}" g, nl
   s" void main(){" g, nl
   s" float seed=0.0;" g, nl
   s" for(int i=0;i<16;++i){memory[i]=memory_val[i];}" g, nl ;

: emit-rgba ( -- )                    \ top <=4 model values -> finalColor
   s" finalColor = clamp(vec4(" g,
   4 0 do
      i 0<> if s" , " g, then
      i vdepth < if  i 2* cells vstk + 2@ g,
      else  i 3 = if s" 1.0" g, else s" 0.0" g, then  then
   loop
   s" ),0.0,1.0);" g, nl
   s" finalColor.rgb *= finalColor.a;" g, nl
   s" }" g, nl ;

\ ---------------------------------------------------------------------
\ Control flow: if / else / then with branch reconciliation.
\ Port of stack_optimizer.js cstack handling.  Where the two branches
\ leave different expressions in a slot, a temp is declared before the
\ `if` and assigned at the end of each branch so the stack is congruent
\ afterwards.  Earlier buffer text is rewritten with insert-at.
\ (Uses Forth if/else/then, so defined before the shadowing primitives.)
\ ---------------------------------------------------------------------

variable ins-off
2variable ins-txt
: insert-at ( a u off -- )            \ insert text (a,u) at buffer offset
   ins-off !  ins-txt 2!
   ins-txt 2@ nip shlen@ + shmax u> abort" shader overflow"
   shader ins-off @ +  dup ins-txt 2@ nip +  shlen@ ins-off @ -  move
   ins-txt 2@  shader ins-off @ +  swap move
   ins-txt 2@ nip shlen +! ;

16 constant cmax
64 constant snapcells                 \ max modelled stack depth (cells) per branch
create c-haselse cmax cells allot
create c-ifoff   cmax cells allot
create c-elseoff cmax cells allot
create c-vd      cmax cells allot      \ entry depth (cells)
create c-vd2     cmax cells allot      \ then-end depth (cells)
create c-vsnap   cmax snapcells * cells allot
create c-vsnap2  cmax snapcells * cells allot
variable fi                            \ current frame index in do-then
variable finaloff

: c-haselse-at ( fidx -- a ) cells c-haselse + ;
: c-ifoff-at   ( fidx -- a ) cells c-ifoff + ;
: c-elseoff-at ( fidx -- a ) cells c-elseoff + ;
: c-vd-at      ( fidx -- a ) cells c-vd + ;
: c-vd2-at     ( fidx -- a ) cells c-vd2 + ;
: snapbase     ( fidx -- a ) snapcells * cells c-vsnap + ;
: snap2base    ( fidx -- a ) snapcells * cells c-vsnap2 + ;
: cpcells ( src n dst -- ) >r cells r> swap move ;
: ?snap ( n -- n ) dup snapcells u> abort" branch stack too deep" ;

create declbuf 2048 allot  variable decllen
create fxAbuf  2048 allot  variable fxAlen
create fxBbuf  2048 allot  variable fxBlen
: decl+ ( a u -- ) declbuf decllen @ +  swap dup >r move  r> decllen +! ;
: fxA+  ( a u -- ) fxAbuf  fxAlen  @ +  swap dup >r move  r> fxAlen  +! ;
: fxB+  ( a u -- ) fxBbuf  fxBlen  @ +  swap dup >r move  r> fxBlen  +! ;

: pair= ( a1 u1 a2 u2 -- flag ) rot = -rot = and ;

variable ob
: reconcile ( otherbase ovsp -- )     \ diff current vstk vs other; build decl/fxA/fxB
   swap ob !
   vsp @ <> abort" branch stack depth mismatch"
   vsp @ 0 ?do
      vstk i cells + 2@  ob @ i cells + 2@  pair= 0= if
         newtmp vt 2!
         s" float " decl+  vt 2@ decl+  s" ;" decl+
         vt 2@ fxA+  s" =" fxA+  vstk i cells + 2@ fxA+  s" ;" fxA+
         vt 2@ fxB+  s" =" fxB+  ob @  i cells + 2@ fxB+  s" ;" fxB+
         vt 2@  vstk i cells + 2!
      then
   2 +loop ;

: do-if ( -- )
   cdepth @ cmax >= abort" if nesting too deep"
   vpop sa 2!
   shlen@  cdepth @ c-ifoff-at !
   s" if ((" g,  sa 2@ g,  s" )!=0.0) {" g, nl
   0  cdepth @ c-haselse-at !
   vstk  vsp @ ?snap  cdepth @ snapbase  cpcells
   vsp @  cdepth @ c-vd-at !
   1 cdepth +! ;

: do-else ( -- )
   cdepth @ 0= abort" else without if"
   cdepth @ 1-  fi !
   shlen@  fi @ c-elseoff-at !
   s" } else {" g, nl
   1  fi @ c-haselse-at !
   vstk  vsp @ ?snap  fi @ snap2base  cpcells
   vsp @  fi @ c-vd2-at !
   fi @ c-vd-at @  vsp !                 \ restore entry stack for else branch
   fi @ snapbase  vsp @  vstk  cpcells ;

: do-then ( -- )
   cdepth @ 0= abort" then without if"
   cdepth @ 1- fi !
   0 decllen !  0 fxAlen !  0 fxBlen !
   fi @ c-haselse-at @ if
      fi @ snap2base  fi @ c-vd2-at @  reconcile   \ current=else-end vs then-end
      shlen@ finaloff !
      s" }" g, nl
      fxAbuf fxAlen @  finaloff @            insert-at    \ else-exit before }
      fxBbuf fxBlen @  fi @ c-elseoff-at @   insert-at    \ then-exit before } else {
      declbuf decllen @  fi @ c-ifoff-at @   insert-at    \ decls before if
   else
      fi @ snapbase  fi @ c-vd-at @  reconcile            \ current=then-end vs entry
      fxAbuf fxAlen @ g,  s" } else {" g, nl               \ then-exit
      fxBbuf fxBlen @ g,  s" }" g, nl                      \ implicit else-exit
      declbuf decllen @  fi @ c-ifoff-at @  insert-at
   then
   cdepth @ 1- cdepth ! ;

\ Preprocess a haiku into one clean line for a single EVALUATE: drop `\`
\ line comments and `( )` comments and fold newlines to spaces.  Doing it in
\ one pass (rather than evaluating line by line) is what lets a colon
\ definition span several source lines -- SwiftForth can't carry an open
\ definition across separate EVALUATE calls.
\ (Uses Forth = case etc., so defined before the shadowing primitives.)
create clean 65536 allot
variable clen
variable pstate                        \ 0 normal, 1 line comment, 2 paren comment
: c>clean ( ch -- ) clean clen @ + c!  1 clen +! ;
: strip ( a u -- a2 u2 )
   0 clen !  0 pstate !
   over + swap ?do
      i c@                                     ( ch )
      pstate @ 0= if                           \ NORMAL
         dup [char] \ = if drop 1 pstate !
         else dup [char] ( = if drop 2 pstate !
         else dup 10 = over 13 = or if drop bl c>clean
         else c>clean then then then
      else pstate @ 1 = if                     \ LINE COMMENT
         10 = if 0 pstate !  bl c>clean then
      else                                     \ PAREN COMMENT
         [char] ) = if 0 pstate !  bl c>clean then
      then then
   loop
   clean clen @ ;

\ ---------------------------------------------------------------------
\ The haiku vocabulary.  From here on these names shadow Forth words
\ whenever `glsl` is in the search order, so nothing below may rely on
\ the Forth meaning of a name it redefines.
\ ---------------------------------------------------------------------

\ Stack manipulation (pure model-stack shuffles, no emission)
: dup   vpop sa 2!  sa 2@ vpush  sa 2@ vpush ;
: over  vpop sb 2!  vpop sa 2!  sa 2@ vpush  sb 2@ vpush  sa 2@ vpush ;
: swap  vpop sb 2!  vpop sa 2!  sb 2@ vpush  sa 2@ vpush ;
: drop  vpop 2drop ;
: rot   vpop sc 2! vpop sb 2! vpop sa 2!  sb 2@ vpush sc 2@ vpush sa 2@ vpush ;
: -rot  vpop sc 2! vpop sb 2! vpop sa 2!  sc 2@ vpush sa 2@ vpush sb 2@ vpush ;
: 2dup  over over ;

\ Inputs / constants
: x s" (gl_FragCoord.x/resolution.x)" vpush ;
: y s" (gl_FragCoord.y/resolution.y)" vpush ;
: mx s" mouse_x" vpush ;
: my s" mouse_y" vpush ;
: t s" time_val" vpush ;
: dt s" time_delta_val" vpush ;
: buttons s" button_val" vpush ;
: pi s" 3.141592653589793" vpush ;
\ Forth Salon rewrites random() into this hash, then renames sin->gsin.
\ seed starts at 0 (WebGL leaves the local unset; drivers zero it).
\ x/y match tpos on a square canvas: 0 at the bottom-left, 1 at the top-right.
: random
   newtmp vt 2!
   head
   s" (seed=fract(gsin(104053.0*seed+mod(time_val,100003.0)+101869.0*(gl_FragCoord.x/resolution.x)+102533.0*(gl_FragCoord.y/resolution.y))*103723.0))" g,
   tail ;
: button  vpop sa 2!  newtmp vt 2!
   head  s" hasbit(button_val, " g, sa 2@ g, s" )" g,  tail ;

\ Audio/Video: not wired to a texture/audio source yet.  Stub with a warning
\ and the fixed values the JS runtime used, so haikus using them still compile.
: unsupported ( a u -- )
   cr ." haiku: '" type ." ' is not supported yet (stubbed)" cr ;
: audio    ( n -- )        s" audio"    unsupported  vpop 2drop ;
: sample   ( x y -- r g b ) s" sample"  unsupported  vpop 2drop vpop 2drop
   s" 0.0" vpush  s" 0.9" vpush  s" 0.7" vpush ;
: bwsample ( x y -- bw )   s" bwsample" unsupported  vpop 2drop vpop 2drop
   s" 0.608" vpush ;

\ Arithmetic
: +  s" +" 2op ;
: *  s" *" 2op ;
: -  s" -" 2op ;
: /  s" /" 2op ;

\ Comparisons
: =   s" ==" 2cmp ;
: <>  s" !=" 2cmp ;
: <   s" <"  2cmp ;
: >   s" >"  2cmp ;
: <=  s" <=" 2cmp ;
: >=  s" >=" 2cmp ;

\ Logic
: and  s" &&" 2logic ;
: or   s" ||" 2logic ;
: not  vpop sa 2!  newtmp vt 2!
   head  s" ((" g, sa 2@ g, s" ==0.0)?1.0:0.0)" g,  tail ;

\ Control flow
: if    do-if ;
: else  do-else ;
: then  do-then ;

\ Min / max / negate
: min  s" min" 2fn ;
: max  s" max" 2fn ;
: negate  vpop sa 2!  newtmp vt 2!
   head  s" (-(" g, sa 2@ g, s" ))" g,  tail ;

\ Math (unary)
: sin s" gsin" 1fn ;   : cos s" gcos" 1fn ;   : tan s" gtan" 1fn ;
: exp s" exp" 1fn ;    : floor s" floor" 1fn ;
: ceil s" ceil" 1fn ;  : abs s" abs" 1fn ;
: log s" log" 1fnabs ; : sqrt s" sqrt" 1fnabs ;

\ Math (binary)
: mod   s" mod" 2fn ;
: atan2 s" atan" 2fn ;
: powop  vpop sb 2!  vpop sa 2!  newtmp vt 2!
   head  s" pow(abs(" g, sa 2@ g, s" ), " g, sb 2@ g, s" )" g,  tail ;
: pow powop ;   : ** powop ;

\ Memory
: @  s" load" 1fn ;
: !  vpop sb 2!  vpop sa 2!
   s" store(" g, sa 2@ g, s" , " g, sb 2@ g, s" );" g, nl ;

\ Return-stack
: >r  vpop rpush ;
: r>  rpop vpush ;
: r@  rpop sa 2!  sa 2@ rpush  sa 2@ vpush ;
: push  vpop rpush ;
: pop   rpop vpush ;

\ Complex ( r i -- ) pairs
: z+  vpop zw1 2! vpop zw2 2! vpop zw3 2! vpop zw4 2!
   newtmp vt 2!  head s" (" g, zw2 2@ g, s"  + " g, zw4 2@ g, s" )" g, tail
   newtmp vt 2!  head s" (" g, zw1 2@ g, s"  + " g, zw3 2@ g, s" )" g, tail ;
: z*  vpop zw1 2! vpop zw2 2! vpop zw3 2! vpop zw4 2!
   newtmp vt 2!  head s" (" g, zw4 2@ g, s"  * " g, zw2 2@ g, s"  - " g, zw3 2@ g, s"  * " g, zw1 2@ g, s" )" g, tail
   newtmp vt 2!  head s" (" g, zw4 2@ g, s"  * " g, zw1 2@ g, s"  + " g, zw3 2@ g, s"  * " g, zw2 2@ g, s" )" g, tail ;

\ ---------------------------------------------------------------------
\ Defining words.  Salon implements `:` / `;` and turns every other
\ unknown token into 0.0.  Forth stays out of the haiku search order
\ (otherwise `i`, `time`, `begin`, ... run the host words), so these
\ two are republished here.  They live in the package wordlist, which
\ is searched; the xts were captured before this definition so the
\ wrappers call the host colon, not themselves.
\ ---------------------------------------------------------------------

' : constant forth-colon
' ; constant forth-semi
' [ constant forth-[
: : forth-colon execute ;
: ; forth-semi execute ; immediate

\ ---------------------------------------------------------------------
\ Public interface.
\ ---------------------------------------------------------------------

\ Runtime guts, shared by the immediate brackets and compile-haiku.
\ forth-[ forces interpret state.  A haiku with an unclosed `:` leaves
\ STATE compiling; the next evaluate would compile into that definition.
: (open)  forth-[ execute  quiet-redef  open-order  save-rec  ['] glsl-recs is rec-forth  new-shader  prefix ;
: (close) emit-rgba  rest-rec  close-order  forth-[ execute  restore-redef ;

public

: [glsl ( -- ) (open)  ; immediate   \ interactive: [glsl <haiku> glsl]
: glsl] ( -- ) (close) ; immediate

\ evaluate failed after (open).  Drop the partial shader and put the
\ search order back.  Defined without if/drop/>r: those names are the
\ haiku primitives here, not Forth's.
: haiku-cleanup ( -- ) rest-rec close-order forth-[ execute restore-redef ;

\ Compile a haiku source string to GLSL (left in the shader buffer).
: compile-haiku ( a u -- ) strip  (open)  evaluate  (close) ;

: shader@ ( -- a u ) shader shlen@ ;
: .shader ( -- ) shader shlen@ type ;
: shaderz ( -- a ) 0 shader-end c!  shader ;   \ NUL-terminated shader

end-package
