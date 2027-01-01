CC      ?= gcc
CFLAGS  ?= -O2 -Wall -Wextra -Werror -std=gnu11
LDFLAGS ?= -lpthread -lm -ldl

all: uv-hwctl uv-gpustress

uv-hwctl: uv-hwctl.c ../kmod/undervolty_smu_uapi.h
	$(CC) $(CFLAGS) -o $@ $< -lpthread -lm

uv-gpustress: uv-gpustress.c uv_gpu_shaders.h
	$(CC) $(CFLAGS) -o $@ $< $(LDFLAGS)

clean:
	rm -f uv-hwctl uv-gpustress
