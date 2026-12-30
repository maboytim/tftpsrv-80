CC_WIN = x86_64-w64-mingw32-gcc
CFLAGS = -O2 -Wall -Wextra

all: windows

windows:
	mkdir -p bin/windows
	$(CC_WIN) $(CFLAGS) src/client/tftp_ping_slip.c -o bin/windows/tftp_ping_slip.exe

clean:
	rm -rf bin/windows/*.exe

