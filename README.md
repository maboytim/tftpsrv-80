# TRS-80 TFTP & Ping Server over SLIP

A lightweight **TFTP** (Trivial File Transfer Protocol) and **ICMP Echo (Ping)** server for **TRS-80 Models I, II, III, and 4** running LS-DOS.

Unlike traditional networking utilities, this project implements **SLIP** (Serial Line Internet Protocol), **IP**, **UDP**, and **ICMP** directly in Z80 assembly over the RS-232 serial port—requiring no external network interface card (NIC) or OS network stack. It includes a companion Windows command-line client that communicates directly over a COM port using SLIP.

---

## Features

* **Zero Network Hardware Required:** Speaks SLIP, IPv4, ICMP, and UDP/TFTP directly over bare RS-232 hardware.
* **Multi-Model TRS-80 Support:** Dedicated builds for Model I, Model II, Model III, and Model 4.
* **Polled & Interrupt-Driven Builds:** Includes standard polled RS-232 servers alongside Interrupt Service Routine (`*isr`) variants for Models II, III, and 4 to handle higher baud rates reliably.
* **Built-in Ping Server:** Responds to ICMP Echo Requests for quick serial link and framing verification.
* **Native Windows SLIP Client:** Standalone Windows executable (`tftp_ping_slip.exe`) that handles SLIP framing directly over a standard USB-to-Serial or hardware COM port—no Windows TAP/TUN drivers or SLIP network adapters needed.

---

## Repository Structure

```text
trs80-slip-tftp/
├── src/
│   ├── trs80/                 # Z80 Assembly source files (.asm)
│   │   ├── tftpsrv1.asm       # TRS-80 Model I (Polled RS-232)
│   │   ├── tftpsrv2.asm       # TRS-80 Model II (Polled RS-232)
│   │   ├── tftpsrv2isr.asm    # TRS-80 Model II (Interrupt-driven)
│   │   ├── tftpsrv3.asm       # TRS-80 Model III (Polled RS-232)
│   │   ├── tftpsrv3isr.asm    # TRS-80 Model III (Interrupt-driven)
│   │   ├── tftpsrv4.asm       # TRS-80 Model 4 (Polled RS-232)
│   │   └── tftpsrv4isr.asm    # TRS-80 Model 4 (Interrupt-driven)
│   └── client/                # Windows C client source
│       └── tftp_ping_slip.c   # Direct COM-port SLIP/TFTP/Ping client
├── bin/                       # Pre-compiled binaries (or attach to GitHub Releases)
│   ├── trs80/                 # LS-DOS executables (.cmd)
│   └── windows/               # Windows executable (tftp_ping_slip.exe)
├── listings/                  # Assembler listing files (.lst) [optional]
├── Makefile                   # Cross-compilation build script
├── .gitignore
├── LICENSE
└── README.md
```

---

## Included Server Binaries

| Model | Polled Binary | Interrupt-Driven (ISR) Binary | Notes |
| :--- | :--- | :--- | :--- |
| **TRS-80 Model I** | `tftpsrv1.cmd` | — | Standard polled RS-232 |
| **TRS-80 Model II** | `tftpsrv2.cmd` | `tftpsrv2isr.cmd` | Z80 SIO / CTC interrupt support on ISR build |
| **TRS-80 Model III** | `tftpsrv3.cmd` | `tftpsrv3isr.cmd` | Recommended ISR build for higher baud rates |
| **TRS-80 Model 4** | `tftpsrv4.cmd` | `tftpsrv4isr.cmd` | Recommended ISR build for higher baud rates |

---

## Hardware & Wiring

1. Connect your PC's serial port (or USB-to-RS232 adapter) to the TRS-80 RS-232 port.
2. Use a **null-modem cable** (or null-modem adapter) so TX and RX lines are crossed appropriately for your specific TRS-80 model.
3. Ensure matching serial parameters (baud rate, 8 data bits, no parity, 1 stop bit — **8N1**) on both the TRS-80 server and the Windows client.

---

## Quick Start

### 1. Start the Server on the TRS-80

Transfer the appropriate `.cmd` binary to your LS-DOS disk and run it from the `LS-DOS Ready` prompt:

```text
TFTPSRV4ISR
```

*(Replace `TFTPSRV4ISR` with the binary matching your TRS-80 model.)*

### 2. Run the Windows Client

Open Command Prompt or PowerShell on Windows and use `tftp_ping_slip.exe` to test connectivity or transfer files:

```powershell
# Test the SLIP link using Ping
tftp_ping_slip.exe --port COM3 ping

# Send a file to the TRS-80
tftp_ping_slip.exe --port COM3 put LOCALFILE.TXT REMOTE/TXT

# Retrieve a file from the TRS-80
tftp_ping_slip.exe --port COM3 get REMOTE/TXT LOCALFILE.TXT
```

*(Adjust `COM3` and command arguments to match your client CLI syntax.)*

---

## Building from Source

### Windows Client (MinGW-w64)

You can compile `tftp_ping_slip.c` on Windows or cross-compile from Linux using `mingw-w64`:

```bash
x86_64-w64-mingw32-gcc -O2 -Wall src/client/tftp_ping_slip.c -o bin/windows/tftp_ping_slip.exe
```

### TRS-80 Z80 Assembly

Assemble the `.asm` files using your preferred Z80 macro assembler (such as `zmac`, `pasmo`, or native TRS-80 `MRAS`/`EDAS`) targeting TRS-80 `/CMD` format.

---

## License

This project is released under the **Unlicense** License. See `LICENSE` for details.
