# UART bring-up tests (Nexys A7)

Standalone tests that prove the UART works on the board before it is connected to the cores.

## Files
| File | Location in repo | Purpose |
|---|---|---|
| `uart_tx.v` | `rtl/periph/` | Transmitter module (8N1), reusable |
| `uart_rx.v` | `rtl/periph/` | Receiver module (8N1, 2-FF synchronizer), reusable |
| `top_hello.v` | `tests/uart/` | **Test 1:** FPGA sends `HELLO` repeatedly (TX only) |
| `top_echo.v` | `tests/uart/` | **Test 2:** FPGA echoes every typed character (RX + TX) |
| `uart_test.xdc` | `constraints/` | Pin constraints for the tests |

## Settings
- Clock: 100 MHz (pin E3), `CLKS_PER_BIT = 868` for 115200 baud
- Serial format: **115200 baud, 8 data bits, no parity, 1 stop bit (8N1), no flow control**
- Pins: `UART_RXD_OUT` = D4 (FPGA to PC), `UART_TXD_IN` = C4 (PC to FPGA), reset = C12 (CPU RESET, active low)
- If the clock is changed (for example 50 MHz), set `CLKS_PER_BIT = clock / 115200`

## How to run
1. Plug the board into the PROG/UART micro-USB port and switch it on.
2. Open Vivado, create a project for the Nexys A7 (`xc7a100tcsg324-1`).
3. Add `rtl/periph/uart_tx.v`, `rtl/periph/uart_rx.v`, the chosen `top_*.v` from this folder, and `constraints/uart_test.xdc`.
4. Right-click the chosen top file, choose **Set as Top**.
5. Run **Generate Bitstream**, then **Open Hardware Manager, Auto Connect, Program Device**.
6. Open a serial terminal (Tera Term or PuTTY) on the board's COM port with the settings above. The port appears as "USB Serial Port (COMx)" in Device Manager.

## Expected results
- **top_hello:** `HELLO` repeats about every 170 ms; LED0 flickers.
- **top_echo:** each typed character appears on screen; LEDs show its ASCII code (`A` = 0x41: LED0 and LED6).

## Troubleshooting
| Symptom | Likely cause |
|---|---|
| Nothing on screen | Wrong COM port, board not programmed, or reset button held |
| Garbage or wrong characters | Terminal speed is not 115200 (Tera Term defaults to 9600) |
| Typed letters show even with the cable unplugged | Terminal "Local echo" is on; turn it off |
| "Access denied" opening the port | Another program (second terminal, etc.) is using it |
| Port vanishes after programming | Normal; close and reopen the terminal connection |