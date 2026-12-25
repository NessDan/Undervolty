CC      ?= gcc
CFLAGS  ?= -O2 -Wall -Wextra -Werror -std=gnu11
LDFLAGS ?= -lpthread -lm

all: uv-hwctl

uv-hwctl: uv-hwctl.c ../kmod/undervolty_smu_uapi.h
	$(CC) $(CFLAGS) -o $@ $< $(LDFLAGS)

clean:
	rm -f uv-hwctl
