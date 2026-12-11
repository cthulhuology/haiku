# Build the native Forth-Haiku runner.
# Requires SwiftForth (sf/sf64) and the sibling repos ffi.f, raylib.f, curl.f
# checked out under ~/forth/ (see README.md).

SF ?= sf

haiku: build.f haiku.f
	$(SF) build.f

run: haiku
	./haiku salon/invaders.forth

show: haiku
	./haiku salon

samples: haiku
	./haiku --samples salon

clean:
	rm -f haiku

.PHONY: run show samples clean
