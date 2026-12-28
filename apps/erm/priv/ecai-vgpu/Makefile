CC ?= cc
CXX ?= c++
CFLAGS ?= -O3
CXXFLAGS ?= -O3
FLAGS = -I. -Wall -Wextra -std=gnu11
.PHONY: all core demo bench test clean compare play vm-kit
RUNTIMES = build/guest/libcudart.so.10.2 build/guest/libcudart.so.11.0 build/guest/libcudart.so.12
all: core demo bench
core: build/ecai-host build/guest/libcuda.so.1 $(RUNTIMES) build/client
build:
	mkdir -p build
build/symbols.o: host/symbols.c vendor/elocate_postings.h | build
	$(CC) $(FLAGS) $(CFLAGS) -c $< -o $@
build/ecai-host: host/service.cpp host/ptx.cpp host/ptx.hpp host/runtime.hpp host/lower.py host/module_image.py host/fatbin.py host/sass.py wire.h build/symbols.o
	$(CXX) -I. -std=gnu++17 -Wall -Wextra $(CXXFLAGS) -fopenmp host/service.cpp host/ptx.cpp build/symbols.o -ldl -o $@ $(LDFLAGS)
build/guest/libcuda.so.1: guest/driver.c guest/gl_driver.c guest/image.h wire.h
	mkdir -p build/guest
	$(CC) $(FLAGS) $(CFLAGS) -fPIC -shared -Wl,-soname,libcuda.so.1 guest/driver.c guest/gl_driver.c -o $@ -ldl $(LDFLAGS)
	ln -sf libcuda.so.1 build/guest/libcuda.so
build/guest/libcudart.so.10.2: ABI=10020
build/guest/libcudart.so.11.0: ABI=11000
build/guest/libcudart.so.12: ABI=12000
$(RUNTIMES): guest/runtime.c guest/runtime.h guest/gl_runtime.c build/guest/libcuda.so.1
	@echo '$(@F) { global: cuda*; __cuda*; local: *; };' >build/$(@F).map
	$(CC) $(FLAGS) $(CFLAGS) -DECAI_ABI_VERSION=$(ABI) -fPIC -shared -Wl,-soname,$(@F) -Wl,--version-script=build/$(@F).map -Wl,-z,defs -Wl,-rpath,'$$ORIGIN' guest/runtime.c guest/gl_runtime.c -Lbuild/guest -l:libcuda.so.1 -pthread -ldl -o $@ $(LDFLAGS)
	@if [ "$(ABI)" = 12000 ]; then ln -sf libcudart.so.12 build/guest/libcudart.so; fi
build/vertex_image.inc: tests/vertex_image.py tests/sass_fixture.py tests/fatbin_fixture.py | build
	python3 -B $< >$@.tmp && mv $@.tmp $@
build/gl-test: tests/gl.c tests/gl_sass.inc build/vertex_image.inc build/guest/libcudart.so.12 | build
	$(CC) $(FLAGS) $(CFLAGS) -Ibuild $< -o $@ -Lbuild/guest -l:libcudart.so.12 -ldl -l:libGL.so.1 -l:libEGL.so.1

build/client: client.c | build
	$(CC) $(FLAGS) $(CFLAGS) client.c -o $@ -ldl $(LDFLAGS)
demo:
	$(MAKE) -C demo
bench:
	$(MAKE) -C bench
test: all build/gl-test
	bash ./test.sh
play: all
	python3 local.py --play
compare: core bench
	sh ./compare.sh
clean:
	rm -f build/guest.tar build/ecai-host build/client build/guest/libcuda.so.1 build/guest/libcuda.so build/guest/libcudart.so* build/gl-test build/vertex_image.inc build/libcudart.so.*.map build/symbols.o build/rift-guest build/ptx-bench
vm-kit: all
	tar -cf build/guest.tar --exclude='*/__pycache__' demo guest.sh lighting.ptx build/rift-guest build/client build/guest Makefile guest host vendor wire.h client.c LICENSE NOTICE bench build/ptx-bench README.md tests run.py local.py check_ptx.py test.sh compare.sh compat doom-eternal.sh erm-ecai-launch
