; ==============================================================================
; TFTP Server + ICMP Ping Server over SLIP for TRS-80 Model II (LS-DOS)
;
; Usage:
;   TFTPSRV              (uses default DOS drive)
;   TFTPSRV :1           (forces all TFTP file operations to Drive :1)
;   TFTPSRV 1            (also accepts bare drive digit 0-7)
;   TFTPSRV -D :1        (also accepts -D :1, -D 1, or /D:1)
;
; ==============================================================================

        ORG     3000H           ; Safe RAM execution address

; --- LS-DOS Supervisor Calls (SVC via RST 28H) ---
SVC_GET     EQU 03H             ; @GET   - Read byte from FCB (DE) into A (Z=1 OK)
SVC_PUT     EQU 04H             ; @PUT   - Write byte in C to FCB (DE) (Z=1 OK)
SVC_KBD     EQU 08H             ; @KBD   - Non-blocking keyboard scan
SVC_DSPLY   EQU 0AH             ; @DSPLY - Display line terminated by 0DH/03H
SVC_TIME    EQU 13H             ; @TIME  - Get system time string into (HL)
SVC_EXIT    EQU 16H             ; @EXIT  - Return to DOS
SVC_ERROR   EQU 1AH             ; @ERROR - Display DOS error code
SVC_INIT    EQU 3AH             ; @INIT  - Open/Create disk file
SVC_OPEN    EQU 3BH             ; @OPEN  - Open existing disk file
SVC_CLOSE   EQU 3CH             ; @CLOSE - Close disk file
SVC_FSPEC   EQU 4EH             ; @FSPEC - Parse filename into FCB

; --- Model II Hardware I/O Ports (Z80-CTC & Z80-SIO) ---
CTC_CH0     EQU 0F0H            ; Z80-CTC Channel 0 (Baud Rate Gen for SIO Ch A RX)
CTC_CH1     EQU 0F1H            ; Z80-CTC Channel 1 (Baud Rate Gen for SIO Ch A TX)
SIO_A_DATA  EQU 0F4H            ; Z80-SIO Channel A Data Register
SIO_B_DATA  EQU 0F5H            ; Z80-SIO Channel B Data Register
SIO_A_CTRL  EQU 0F6H            ; Z80-SIO Channel A Control / Status Register
SIO_B_CTRL  EQU 0F7H            ; Z80-SIO Channel B Control / Status Register (WR2 lives here)

; --- SLIP Framing Constants (RFC 1055) ---
SLIP_END     EQU 0C0H           ; Frame End
SLIP_ESC     EQU 0DBH           ; Frame Escape
SLIP_ESC_END EQU 0DCH           ; Transposed Frame End
SLIP_ESC_ESC EQU 0DDH           ; Transposed Frame Escape

; --- IP / ICMP / TFTP Constants ---
IP_PROTO_ICMP    EQU 1          ; ICMP Protocol
IP_PROTO_UDP     EQU 17         ; UDP Protocol

ICMP_ECHO_REPLY  EQU 0          ; ICMP Echo Reply
ICMP_ECHO_REQ    EQU 8          ; ICMP Echo Request

TFTP_SERVER_PORT EQU 69         ; Standard TFTP UDP Port 69

TFTP_RRQ         EQU 1          ; Read Request (Client downloads from TRS-80)
TFTP_WRQ         EQU 2          ; Write Request (Client uploads to TRS-80)
TFTP_DATA        EQU 3          ; Data Packet
TFTP_ACK         EQU 4          ; Acknowledgment
TFTP_ERR         EQU 5          ; Error Packet

; --- Server State Constants ---
STATE_IDLE       EQU 0          ; Waiting for RRQ, WRQ, or Ping
STATE_RRQ        EQU 1          ; Sending file to client (waiting for ACK)
STATE_WRQ        EQU 2          ; Receiving file from client (waiting for DATA)

; ==============================================================================
; ENTRY POINT (HL points to LS-DOS command-line arguments)
; ==============================================================================
START:
        CALL    PARSE_CMD_LINE   ; Parse optional drive argument (e.g. :1 or 1)
        JP      C, CMD_USAGE_ERR ; Exit cleanly if invalid command-line syntax

        CALL    DETECT_TIMER_PTR ; Probe Model II LS-DOS TIMER$ at 002CH
        CALL    INIT_RS232       ; Initialize Z80-CTC + Z80-SIO Ch A

        XOR     A
        LD      (SRV_STATE), A  ; Start in STATE_IDLE

        LD      HL, MSG_BANNER
        LD      A, SVC_DSPLY
        RST     28H
        LD      HL, MSG_NETCFG
        LD      A, SVC_DSPLY
        RST     28H
        LD      HL, MSG_DRVCFG
        LD      A, SVC_DSPLY
        RST     28H
        LD      HL, MSG_LISTEN
        LD      A, SVC_DSPLY
        RST     28H

        JP      MAIN_LOOP       ; Enter main server loop

CMD_USAGE_ERR:
        LD      HL, MSG_USAGE
        LD      A, SVC_DSPLY
        RST     28H
        LD      HL, 1
        LD      A, SVC_EXIT
        RST     28H

; ==============================================================================
; PARSE COMMAND-LINE DRIVE OPTION
; HL points to command-line buffer terminated by 0DH in LS-DOS.
; Accepts:
;   TFTPSRV              -> TARGET_DRIVE = 0FFH (default DOS drive)
;   TFTPSRV :1           -> TARGET_DRIVE = '1'  (forces Drive :1)
;   TFTPSRV 1            -> TARGET_DRIVE = '1'  (forces Drive :1)
;   TFTPSRV -D :1        -> TARGET_DRIVE = '1'  (forces Drive :1)
;   TFTPSRV /D:1         -> TARGET_DRIVE = '1'  (forces Drive :1)
; Returns Carry = 0 on valid args, Carry = 1 on syntax/range error
; ==============================================================================
PARSE_CMD_LINE:
        LD      A, 0FFH
        LD      (TARGET_DRIVE), A

SKIP_CMD_SP:
        LD      A, (HL)
        CP      ' '
        JR      NZ, CHK_CMD_END
        INC     HL
        JR      SKIP_CMD_SP

CHK_CMD_END:
        CP      0DH             ; End of command line -> use default drive
        JR      Z, CMD_OK

        ; Check for optional '-D' or '/D' flag prefix
        CP      '-'
        JR      Z, PARSE_D_FLAG
        CP      '/'
        JR      Z, PARSE_D_FLAG
        JR      PARSE_DRV_SPEC

PARSE_D_FLAG:
        INC     HL
        LD      A, (HL)
        AND     5FH             ; Uppercase
        CP      'D'
        JR      NZ, CMD_ERR
        INC     HL

SKIP_FLAG_SP:
        LD      A, (HL)
        CP      ' '
        JR      NZ, PARSE_DRV_SPEC
        INC     HL
        JR      SKIP_FLAG_SP

PARSE_DRV_SPEC:
        CP      ':'             ; Optional leading colon (e.g. ':1')
        JR      NZ, CHK_DRV_DIGIT
        INC     HL
        LD      A, (HL)

CHK_DRV_DIGIT:
        CP      '0'
        JR      C, CMD_ERR
        CP      '7' + 1         ; LS-DOS supports drives 0..7
        JR      NC, CMD_ERR
        LD      (TARGET_DRIVE), A

        ; Update startup display string: "Target Drive: :X"
        LD      B, A            ; Save drive digit in B
        LD      A, ':'
        LD      (MSG_DRV_SPEC), A
        LD      A, B
        LD      (MSG_DRV_SPEC + 1), A
        LD      A, 0DH
        LD      (MSG_DRV_SPEC + 2), A

        ; Ensure only trailing spaces remain before 0DH
        INC     HL
CHK_TRAIL_SP:
        LD      A, (HL)
        CP      0DH
        JR      Z, CMD_OK
        CP      ' '
        JR      NZ, CMD_ERR
        INC     HL
        JR      CHK_TRAIL_SP

CMD_OK:
        OR      A               ; Clear Carry = Valid
        RET

CMD_ERR:
        SCF                     ; Set Carry = Invalid syntax
        RET

; ==============================================================================
; DETECT LIVE HEARTBEAT COUNTER ADDRESS (TIMER$)
; Probes Model II LS-DOS 6.x TIMER$ (002CH @ 30 Hz, or 002DH fallback).
; If not incrementing, falls back to calibrated 4 MHz software loop.
; ==============================================================================
DETECT_TIMER_PTR:
        LD      DE, 002CH       ; Model II LS-DOS 6.x TIMER$ (30 Hz heartbeat)
        CALL    TEST_TICK_ADDR
        JR      Z, TIMER_FOUND

        LD      DE, 002DH       ; Alternate TIMER$ offset in some 6.x builds
        CALL    TEST_TICK_ADDR
        JR      Z, TIMER_FOUND

        ; Fallback if no hardware tick detected
        XOR     A
        LD      (TIMER_VALID), A
        RET

TIMER_FOUND:
        LD      (TIMER_ADDR), DE
        LD      A, 1
        LD      (TIMER_VALID), A
        RET

; --- Test if byte at (DE) increments within ~80ms (Returns Z=1 if ticking) ---
TEST_TICK_ADDR:
        LD      A, (DE)
        LD      C, A
        LD      HL, 24000       ; Scaled for Model II 4 MHz Z80A
TEST_TICK_LP:
        LD      A, (DE)
        CP      C
        JR      NZ, TICK_ACTIVE
        DEC     HL
        LD      A, H
        OR      L
        JR      NZ, TEST_TICK_LP
        OR      1               ; Z = 0 (Not ticking)
        RET
TICK_ACTIVE:
        XOR     A               ; Z = 1 (Live tick confirmed)
        RET

; ==============================================================================
; MAIN SERVER LOOP
; ==============================================================================
MAIN_LOOP:
        ; 1. Poll keyboard for BREAK (03H / 80H) or ESC (1BH)
        LD      A, SVC_KBD
        RST     28H
        JR      NZ, POLL_NETWORK
        CP      03H             ; Model 2 BREAK key (^C)
        JP      Z, EXIT_SERVER
        CP      80H             ; Alternate BREAK code
        JP      Z, EXIT_SERVER
        CP      1BH             ; ESC key
        JP      Z, EXIT_SERVER

POLL_NETWORK:
        ; 2. Poll SLIP interface (~3.0s timeout when active, ~0.4s when idle)
        CALL    SLIP_RECV
        JR      NC, GOT_PACKET

        ; --- Handle Timeout if a TFTP Transfer is Active ---
        LD      A, (SRV_STATE)
        OR      A
        JR      Z, MAIN_LOOP    ; Idle -> keep polling

        ; Increment retry counter; abort transfer after 8 consecutive timeouts
        LD      HL, RETRY_CNT
        INC     (HL)
        LD      A, (HL)
        CP      8
        JR      C, DO_RETRANSMIT

        ; Transfer timed out: close file and return to IDLE
        CALL    ABORT_TRANSFER
        LD      HL, MSG_CRLF
        LD      A, SVC_DSPLY
        RST     28H
        LD      HL, MSG_TIMEOUT
        LD      A, SVC_DSPLY
        RST     28H
        JR      MAIN_LOOP

DO_RETRANSMIT:
        ; Print 'R' on console to show retransmission attempt
        LD      HL, MSG_RETRY
        LD      A, SVC_DSPLY
        RST     28H

        LD      A, (SRV_STATE)
        CP      STATE_RRQ
        JR      Z, RETX_RRQ_DATA

        ; STATE_WRQ: Retransmit ACK for LAST_ACK_BLK
        LD      DE, (LAST_ACK_BLK)
        CALL    SEND_TFTP_ACK
        JR      MAIN_LOOP

RETX_RRQ_DATA:
        ; STATE_RRQ: Retransmit cached DATA block in TX_BUF
        LD      BC, (LAST_TX_LEN)
        LD      HL, TX_BUF
        CALL    SLIP_SEND
        JR      MAIN_LOOP

; ==============================================================================
; INCOMING IPv4 PACKET DISPATCHER
; ==============================================================================
GOT_PACKET:
        ; Minimum IPv4 header is 20 bytes
        LD      A, B
        OR      A
        JR      NZ, CHK_IP_VER
        LD      A, C
        CP      20
        JR      C, MAIN_LOOP

CHK_IP_VER:
        ; Verify IPv4 Version == 4
        LD      A, (RX_BUF + 0)
        AND     0F0H
        CP      40H
        JR      NZ, MAIN_LOOP

        ; Verify Destination IP matches OUR_IP (192.168.7.1) or subnet broadcast
        CALL    CHECK_DEST_IP
        JR      NZ, MAIN_LOOP

        ; Calculate IP Header Length (IHL * 4) -> store in (IP_HDR_LEN)
        LD      A, (RX_BUF + 0)
        AND     0FH
        ADD     A, A
        ADD     A, A
        LD      (IP_HDR_LEN), A

        ; Dispatch by IPv4 Protocol
        LD      A, (RX_BUF + 9)
        CP      IP_PROTO_ICMP
        JR      NZ, CHK_UDP_PKT

        CALL    HANDLE_ICMP     ; Always respond to ICMP Echo Requests
        JP      MAIN_LOOP

CHK_UDP_PKT:
        CP      IP_PROTO_UDP
        JP      NZ, MAIN_LOOP

        ; Point IX to start of UDP Header (RX_BUF + IP_HDR_LEN)
        LD      A, (IP_HDR_LEN)
        LD      E, A
        LD      D, 0
        LD      IX, RX_BUF
        ADD     IX, DE

        ; Verify IPv4 Header & RFC 768 UDP Checksums (logs 'C' & drops if bad)
        CALL    VERIFY_RX_CSUMS
        JP      NZ, MAIN_LOOP

        ; Check UDP Destination Port (Big-Endian at IX+2..IX+3)
        LD      D, (IX+2)
        LD      E, (IX+3)     ; DE = Destination UDP Port

        ; Is Destination Port == 69?
        LD      A, D
        OR      A
        JP      NZ, MAIN_LOOP
        LD      A, E
        CP      TFTP_SERVER_PORT
        JP      NZ, MAIN_LOOP

        ; Check TFTP Opcode (IX+8..IX+9)
        LD      A, (IX+8)
        OR      A
        JP      NZ, SEND_ERR_ILLOP
        LD      A, (IX+9)
        CP      TFTP_RRQ
        JP      Z, HANDLE_NEW_REQ
        CP      TFTP_WRQ
        JP      Z, HANDLE_NEW_REQ

        ; Otherwise packet is DATA (3), ACK (4), or ERR (5) for an active transfer
        LD      A, (SRV_STATE)
        OR      A
        JP      Z, MAIN_LOOP    ; No active transfer -> ignore

        ; Verify Source IP matches CLIENT_IP
        LD      HL, RX_BUF + 12
        LD      DE, CLIENT_IP
        CALL    CMP_4BYTES
        JP      NZ, MAIN_LOOP

        ; Verify Source UDP Port matches CLIENT_TID
        LD      D, (IX+0)
        LD      E, (IX+1)
        LD      HL, (CLIENT_TID)
        OR      A
        SBC     HL, DE
        JP      NZ, MAIN_LOOP

        ; Route to active RRQ or WRQ handler (IX points to UDP header)
        LD      A, (SRV_STATE)
        CP      STATE_RRQ
        JP      Z, HANDLE_RRQ_PKT
        CP      STATE_WRQ
        JP      Z, HANDLE_WRQ_PKT
        JP      MAIN_LOOP

; ==============================================================================
; NEW TFTP REQUEST HANDLER ON PORT 69 (RRQ OR WRQ)
; IX points to start of UDP header
; ==============================================================================
HANDLE_NEW_REQ:
        ; Check if a transfer is already active
        LD      A, (SRV_STATE)
        OR      A
        JR      Z, ACCEPT_NEW_REQ

        ; Deduplicate repeated RRQ/WRQ from the same client IP & UDP Source Port
        LD      HL, RX_BUF + 12
        LD      DE, CLIENT_IP
        CALL    CMP_4BYTES
        JR      NZ, ABORT_AND_ACCEPT

        LD      D, (IX+0)
        LD      E, (IX+1)
        LD      HL, (CLIENT_TID)
        OR      A
        SBC     HL, DE
        JR      NZ, ABORT_AND_ACCEPT

        LD      A, (IX+9)
        LD      B, A
        LD      A, (SRV_STATE)
        CP      B
        JR      NZ, ABORT_AND_ACCEPT

        ; Duplicate initial request while floppy was spinning up -> ignore
        JP      MAIN_LOOP

ABORT_AND_ACCEPT:
        CALL    ABORT_TRANSFER

ACCEPT_NEW_REQ:
        ; Capture Client IP (RX_BUF + 12..15)
        LD      HL, RX_BUF + 12
        LD      DE, CLIENT_IP
        LD      BC, 4
        LDIR

        ; Capture Client UDP Source Port (CLIENT_TID, big-endian -> little-endian)
        LD      A, (IX+0)
        LD      (CLIENT_TID + 1), A
        LD      A, (IX+1)
        LD      (CLIENT_TID), A

        ; Reset byte, block, UART error, and checksum error counters
        LD      HL, 0
        LD      (TOTAL_BYTES), HL
        LD      (TOTAL_BYTES + 2), HL
        LD      (BLK_COUNT), HL
        XOR     A
        LD      (URX_ERR), A
        LD      (RX_CSUM_ERR), A

        ; Dispatch RRQ vs WRQ
        LD      A, (IX+9)
        CP      TFTP_RRQ
        JR      Z, START_RRQ
        CP      TFTP_WRQ
        JP      Z, START_WRQ
        JP      SEND_ERR_ILLOP

; ------------------------------------------------------------------------------
; START_RRQ: Client wants to READ (download) a file from TRS-80 disk
; ------------------------------------------------------------------------------
START_RRQ:
        CALL    PARSE_TFTP_FILENAME
        JP      C, SEND_ERR_NOTFOUND

        ; Print "[GET] <CLIENT_IP> -> <FILENAME[:DRV]> "
        LD      HL, MSG_RRQ_TAG
        LD      A, SVC_DSPLY
        RST     28H
        LD      HL, CLIENT_IP
        CALL    PRINT_IP
        LD      HL, MSG_ARROW
        LD      A, SVC_DSPLY
        RST     28H
        LD      HL, DOS_FN_DISP
        LD      A, SVC_DSPLY
        RST     28H

        ; Open existing file on LS-DOS disk via @OPEN
        LD      DE, FCB
        LD      HL, FCB_BUF
        LD      B, 0            ; LRL = 256 (byte-stream mode)
        LD      A, SVC_OPEN
        RST     28H
        JP      NZ, RRQ_OPEN_FAILED

        ; Initialize RRQ server state
        LD      A, STATE_RRQ
        LD      (SRV_STATE), A
        XOR     A
        LD      (RETRY_CNT), A
        LD      (EOF_FLAG), A
        LD      HL, 1
        LD      (CUR_BLOCK), HL

        ; Read Block #1 from disk and transmit DATA packet from Port 69
        CALL    SEND_NEXT_DATA_BLK
        JP      MAIN_LOOP

RRQ_OPEN_FAILED:
        LD      HL, MSG_ERR_FNF
        LD      A, SVC_DSPLY
        RST     28H
        JP      SEND_ERR_NOTFOUND

; ------------------------------------------------------------------------------
; START_WRQ: Client wants to WRITE (upload) a file onto TRS-80 disk
; ------------------------------------------------------------------------------
START_WRQ:
        CALL    PARSE_TFTP_FILENAME
        JP      C, SEND_ERR_ACCESS

        ; Print "[PUT] <CLIENT_IP> -> <FILENAME[:DRV]> "
        LD      HL, MSG_WRQ_TAG
        LD      A, SVC_DSPLY
        RST     28H
        LD      HL, CLIENT_IP
        CALL    PRINT_IP
        LD      HL, MSG_ARROW
        LD      A, SVC_DSPLY
        RST     28H
        LD      HL, DOS_FN_DISP
        LD      A, SVC_DSPLY
        RST     28H

        ; Create/Overwrite file on LS-DOS disk via @INIT
        LD      DE, FCB
        LD      HL, FCB_BUF
        LD      B, 0            ; LRL = 256 (byte-stream mode)
        LD      A, SVC_INIT
        RST     28H
        JP      NZ, WRQ_INIT_FAILED

        ; Initialize WRQ server state
        LD      A, STATE_WRQ
        LD      (SRV_STATE), A
        XOR     A
        LD      (RETRY_CNT), A
        LD      HL, 1
        LD      (CUR_BLOCK), HL
        LD      HL, 0
        LD      (LAST_ACK_BLK), HL

        ; Send ACK Block #0 from Port 69 to tell client to start sending Block #1
        LD      DE, 0
        CALL    SEND_TFTP_ACK
        JP      MAIN_LOOP

WRQ_INIT_FAILED:
        LD      HL, MSG_ERR_ACC
        LD      A, SVC_DSPLY
        RST     28H
        JP      SEND_ERR_ACCESS

; ==============================================================================
; ACTIVE RRQ HANDLER (EXPECTING TFTP ACK FROM CLIENT ON PORT 69)
; IX points to UDP Header
; ==============================================================================
HANDLE_RRQ_PKT:
        LD      A, (IX+9)
        CP      TFTP_ERR
        JR      Z, RRQ_ABORT
        CP      TFTP_ACK
        JP      NZ, MAIN_LOOP

        ; Extract ACK Block Number (Big-Endian at IX+10..IX+11)
        LD      D, (IX+10)
        LD      E, (IX+11)
        LD      HL, (CUR_BLOCK)
        OR      A
        SBC     HL, DE
        JP      NZ, MAIN_LOOP   ; Ignore duplicate/out-of-order ACK

        ; Reset retry counter and increment confirmed block count
        XOR     A
        LD      (RETRY_CNT), A
        LD      HL, (BLK_COUNT)
        INC     HL
        LD      (BLK_COUNT), HL

        ; Print progress dot '.'
        LD      HL, MSG_DOT
        LD      A, SVC_DSPLY
        RST     28H

        ; Check if the packet just ACKed was the final block (< 512 bytes)
        LD      A, (EOF_FLAG)
        OR      A
        JR      NZ, RRQ_COMPLETE

        ; Advance to next block and transmit
        LD      HL, (CUR_BLOCK)
        INC     HL
        LD      (CUR_BLOCK), HL
        CALL    SEND_NEXT_DATA_BLK
        JP      MAIN_LOOP

RRQ_COMPLETE:
        LD      DE, FCB
        LD      A, SVC_CLOSE
        RST     28H
        XOR     A
        LD      (SRV_STATE), A
        CALL    PRINT_TRANSFER_SUMMARY
        JP      MAIN_LOOP

RRQ_ABORT:
        CALL    ABORT_TRANSFER
        LD      HL, MSG_CRLF
        LD      A, SVC_DSPLY
        RST     28H
        LD      HL, MSG_CLI_ERR
        LD      A, SVC_DSPLY
        RST     28H
        JP      MAIN_LOOP

; ==============================================================================
; ACTIVE WRQ HANDLER (EXPECTING TFTP DATA FROM CLIENT ON PORT 69)
; IX points to UDP Header
; ==============================================================================
HANDLE_WRQ_PKT:
        LD      A, (IX+9)
        CP      TFTP_ERR
        JP      Z, WRQ_ABORT
        CP      TFTP_DATA
        JP      NZ, MAIN_LOOP

        ; Extract DATA Block Number (Big-Endian at IX+10..IX+11)
        LD      D, (IX+10)
        LD      E, (IX+11)

        ; Check if it's a duplicate of LAST_ACK_BLK -> re-ACK it
        LD      HL, (LAST_ACK_BLK)
        OR      A
        SBC     HL, DE
        JR      NZ, CHK_EXPECTED_WRQ_BLK
        LD      HL, MSG_RETRY
        LD      A, SVC_DSPLY
        RST     28H
        LD      DE, (LAST_ACK_BLK)
        CALL    SEND_TFTP_ACK
        JP      MAIN_LOOP

CHK_EXPECTED_WRQ_BLK:
        ; Must match CUR_BLOCK
        LD      HL, (CUR_BLOCK)
        OR      A
        SBC     HL, DE
        JP      NZ, MAIN_LOOP

        ; Calculate Data Payload Length = UDP_Len (IX+4..IX+5) - 12 (8B UDP + 4B TFTP)
        LD      B, (IX+4)
        LD      C, (IX+5)
        LD      A, C
        SUB     12
        LD      C, A
        LD      A, B
        SBC     A, 0
        LD      B, A            ; BC = Payload byte count

        ; Add BC to 32-bit TOTAL_BYTES counter
        CALL    ADD_TOTAL_BYTES

        ; Write BC bytes to disk via @PUT (SVC 04H: byte in C, FCB in DE)
        LD      A, B
        OR      C
        JR      Z, WRQ_BLOCK_WRITTEN

        PUSH    BC              ; Save original payload byte count (0..512) for final-block check

        ; HL = IX + 12 (Start of TFTP data payload inside RX_BUF)
        PUSH    IX
        POP     HL
        LD      DE, 12
        ADD     HL, DE

WRQ_DISK_LP:
        PUSH    HL
        PUSH    BC
        LD      C, (HL)         ; @PUT expects byte to write in C
        LD      DE, FCB         ; @PUT expects FCB pointer in DE
        LD      A, SVC_PUT      ; SVC 04H (@PUT)
        RST     28H
        JR      NZ, WRQ_DISK_FULL
        POP     BC
        POP     HL
        INC     HL
        DEC     BC
        LD      A, B
        OR      C
        JR      NZ, WRQ_DISK_LP
        POP     BC              ; Restore original payload byte count (0..512)

WRQ_BLOCK_WRITTEN:
        ; Check if final packet (< 512 bytes) -> close file BEFORE sending final ACK
        LD      HL, 512
        OR      A
        SBC     HL, BC
        JR      NZ, WRQ_FINAL_BLOCK

        ; Full 512B block: Save ACK block number & update state BEFORE sending ACK
        LD      DE, (CUR_BLOCK)
        LD      (LAST_ACK_BLK), DE

        ; Reset retry counter and increment confirmed block count
        XOR     A
        LD      (RETRY_CNT), A
        LD      HL, (BLK_COUNT)
        INC     HL
        LD      (BLK_COUNT), HL

        ; Print progress dot '.' BEFORE sending ACK so LS-DOS video finishes first
        LD      HL, MSG_DOT
        LD      A, SVC_DSPLY
        RST     28H

        ; Advance expected block number
        LD      HL, (CUR_BLOCK)
        INC     HL
        LD      (CUR_BLOCK), HL

        ; Now send ACK for LAST_ACK_BLK so client starts sending next block
        LD      DE, (LAST_ACK_BLK)
        CALL    SEND_TFTP_ACK
        JP      MAIN_LOOP

WRQ_FINAL_BLOCK:
        ; Close disk file first so final @CLOSE sector flush completes safely
        LD      DE, FCB
        LD      A, SVC_CLOSE
        RST     28H

        ; Save ACK block number & update state BEFORE sending ACK
        LD      DE, (CUR_BLOCK)
        LD      (LAST_ACK_BLK), DE

        ; Increment confirmed block count
        LD      HL, (BLK_COUNT)
        INC     HL
        LD      (BLK_COUNT), HL

        ; Print progress dot '.' BEFORE sending ACK so LS-DOS video finishes first
        LD      HL, MSG_DOT
        LD      A, SVC_DSPLY
        RST     28H

        ; Send final ACK
        LD      DE, (LAST_ACK_BLK)
        CALL    SEND_TFTP_ACK

        XOR     A
        LD      (SRV_STATE), A
        CALL    PRINT_TRANSFER_SUMMARY
        JP      MAIN_LOOP

WRQ_DISK_FULL:
        POP     BC              ; Clean inner PUSH BC
        POP     HL              ; Clean inner PUSH HL
        POP     BC              ; Clean outer PUSH BC (original payload length)
        CALL    ABORT_TRANSFER
        LD      HL, MSG_CRLF
        LD      A, SVC_DSPLY
        RST     28H
        LD      HL, MSG_ERR_DISK
        LD      A, SVC_DSPLY
        RST     28H
        LD      B, 3            ; TFTP Error Code 3: Disk full or allocation exceeded
        LD      HL, ERR_STR_DISK
        CALL    SEND_TFTP_ERROR
        JP      MAIN_LOOP

WRQ_ABORT:
        CALL    ABORT_TRANSFER
        LD      HL, MSG_CRLF
        LD      A, SVC_DSPLY
        RST     28H
        LD      HL, MSG_CLI_ERR
        LD      A, SVC_DSPLY
        RST     28H
        JP      MAIN_LOOP

; ==============================================================================
; READ NEXT 512-BYTE BLOCK FROM DISK & SEND TFTP DATA PACKET
; ==============================================================================
SEND_NEXT_DATA_BLK:
        ; Build TFTP DATA Header at TX_BUF + 28
        LD      HL, TX_BUF + 28
        LD      (HL), 0
        INC     HL
        LD      (HL), TFTP_DATA
        INC     HL
        LD      A, (CUR_BLOCK + 1)
        LD      (HL), A         ; Block # High Byte
        INC     HL
        LD      A, (CUR_BLOCK)
        LD      (HL), A         ; Block # Low Byte
        INC     HL              ; HL = TX_BUF + 32 (Data payload buffer)

        LD      BC, 0           ; Total bytes read for this TFTP block (0..512)
READ_BLK_LP:
        ; Check if we have read 512 bytes
        LD      A, B
        CP      2               ; BC == 512 (0x0200)?
        JR      Z, BUILD_DATA_PKT

        PUSH    HL
        PUSH    BC
        LD      DE, FCB         ; @GET expects FCB pointer in DE
        LD      A, SVC_GET      ; SVC 03H (@GET) - returns byte in A (Z=1 OK, Z=0 EOF/Err)
        RST     28H
        JR      NZ, READ_HIT_EOF
        POP     BC
        POP     HL
        LD      (HL), A         ; Store byte into TX_BUF
        INC     HL
        INC     BC
        JR      READ_BLK_LP

READ_HIT_EOF:
        POP     BC
        POP     HL
        LD      A, 1
        LD      (EOF_FLAG), A   ; Mark EOF so ACK closes the file

BUILD_DATA_PKT:
        ; Add BC bytes read to TOTAL_BYTES counter
        CALL    ADD_TOTAL_BYTES

        ; TFTP Payload Length = 4 + BC
        LD      HL, 4
        ADD     HL, BC          ; HL = TFTP payload length
        CALL    WRAP_AND_SEND_UDP
        LD      (LAST_TX_LEN), BC ; Save frame length for retransmission
        RET

; ==============================================================================
; FILENAME PARSER: TRANSLATES CLIENT FILENAME (e.g. TEST.BIN) TO LDOS (TEST/BIN)
; AND APPLIES COMMAND-LINE TARGET_DRIVE (e.g. TEST/BIN:1) IF SPECIFIED.
; IX points to UDP Header (filename starts at IX+10)
; Returns Carry = 0 on valid FCB, Carry = 1 on invalid filename
; ==============================================================================
PARSE_TFTP_FILENAME:
        PUSH    IX
        POP     HL
        LD      DE, 10
        ADD     HL, DE          ; HL = Start of null-terminated filename in RRQ/WRQ
        LD      DE, DOS_FN_BUF
        LD      B, 20           ; Max base filename length (leaves room for :d)
        XOR     A
        LD      (HAS_DRV_SPEC), A

FN_TRANS_LP:
        LD      A, (HL)
        OR      A               ; End of null-terminated string?
        JR      Z, FN_TRANS_END

        ; Strip directory paths if client sent '/' or ' ' before filename
        CP      '/'
        JR      Z, RESET_FN_PTR
        CP      ' '
        JR      Z, RESET_FN_PTR

        ; Check if client explicitly included a ':' drive specifier
        CP      ':'
        JR      NZ, CHK_EXT_DOT
        LD      C, A
        LD      A, 1
        LD      (HAS_DRV_SPEC), A
        LD      A, C
        JR      STORE_FN_CHAR

CHK_EXT_DOT:
        ; Translate '.' extension separator to LS-DOS '/'
        CP      '.'
        JR      NZ, STORE_FN_CHAR
        LD      A, '/'
        JR      STORE_FN_CHAR

RESET_FN_PTR:
        LD      DE, DOS_FN_BUF
        LD      B, 20
        XOR     A
        LD      (HAS_DRV_SPEC), A
        INC     HL
        JR      FN_TRANS_LP

STORE_FN_CHAR:
        ; Convert lowercase a-z to uppercase A-Z
        CP      'a'
        JR      C, NO_UPCASE
        CP      'z' + 1
        JR      NC, NO_UPCASE
        AND     5FH
NO_UPCASE:
        LD      (DE), A
        INC     DE
        INC     HL
        DJNZ    FN_TRANS_LP

FN_TRANS_END:
        ; Append ':d' if TARGET_DRIVE was specified on command line AND
        ; the client didn't already supply an explicit ':d' suffix
        LD      A, (TARGET_DRIVE)
        CP      0FFH            ; 0FFH = default DOS drive
        JR      Z, TERMINATE_DOS_FN

        LD      A, (HAS_DRV_SPEC)
        OR      A
        JR      NZ, TERMINATE_DOS_FN

        LD      A, ':'
        LD      (DE), A
        INC     DE
        LD      A, (TARGET_DRIVE)
        LD      (DE), A
        INC     DE

TERMINATE_DOS_FN:
        ; Terminate DOS_FN_BUF with 0DH (for @FSPEC)
        LD      A, 0DH
        LD      (DE), A

        ; Copy to display buffer terminated by 03H (no CR/LF) so dots follow inline
        LD      HL, DOS_FN_BUF
        LD      DE, DOS_FN_DISP
COPY_DISP_LP:
        LD      A, (HL)
        CP      0DH
        JR      Z, COPY_DISP_DONE
        LD      (DE), A
        INC     HL
        INC     DE
        JR      COPY_DISP_LP
COPY_DISP_DONE:
        LD      A, ' '
        LD      (DE), A
        INC     DE
        LD      A, 03H          ; 03H = End of @DSPLY string without newline
        LD      (DE), A

        ; Parse into 32-byte File Control Block via @FSPEC
        LD      HL, DOS_FN_BUF
        LD      DE, FCB
        LD      A, SVC_FSPEC
        RST     28H
        JR      NZ, FN_PARSE_ERR
        OR      A               ; Clear Carry = Success
        RET

FN_PARSE_ERR:
        SCF                     ; Set Carry = Error
        RET

; ==============================================================================
; TFTP PACKET SENDERS (ACK & ERROR)
; ==============================================================================
SEND_TFTP_ACK:
        LD      HL, TX_BUF + 28
        LD      (HL), 0
        INC     HL
        LD      (HL), TFTP_ACK
        INC     HL
        LD      (HL), D         ; Block # High Byte
        INC     HL
        LD      (HL), E         ; Block # Low Byte
        LD      HL, 4
        JR      WRAP_AND_SEND_UDP

SEND_ERR_NOTFOUND:
        LD      B, 1            ; Error 1: File not found
        LD      HL, ERR_STR_FNF
        JR      SEND_TFTP_ERROR

SEND_ERR_ACCESS:
        LD      B, 2            ; Error 2: Access violation / cannot create
        LD      HL, ERR_STR_ACC
        JR      SEND_TFTP_ERROR

SEND_ERR_ILLOP:
        LD      B, 4            ; Error 4: Illegal TFTP operation
        LD      HL, ERR_STR_ILL

SEND_TFTP_ERROR:
        LD      DE, TX_BUF + 28
        XOR     A
        LD      (DE), A
        INC     DE
        LD      A, TFTP_ERR
        LD      (DE), A
        INC     DE
        XOR     A
        LD      (DE), A
        INC     DE
        LD      A, B            ; TFTP Error Code
        LD      (DE), A
        INC     DE

ERR_STR_LP:
        LD      A, (HL)
        LD      (DE), A
        INC     HL
        INC     DE
        OR      A
        JR      NZ, ERR_STR_LP

        ; Calculate TFTP Error payload length = DE - (TX_BUF + 28)
        EX      DE, HL
        LD      DE, TX_BUF + 28
        OR      A
        SBC     HL, DE
        CALL    WRAP_AND_SEND_UDP
        XOR     A
        LD      (SRV_STATE), A
        JP      MAIN_LOOP

; ==============================================================================
; UDP & IPv4 ENCAPSULATION (HL = TFTP Payload Length)
; Always sends from UDP Source Port 69 (TFTP_SERVER_PORT)
; Computes full UDP pseudo-header checksum + IPv4 header checksum
; Returns total IP packet length in BC
; ==============================================================================
WRAP_AND_SEND_UDP:
        ; 1. Build 8-byte UDP Header at TX_BUF + 20
        LD      BC, 8
        ADD     HL, BC          ; HL = UDP Length (8 + TFTP Payload)
        LD      (UDP_LEN_TMP), HL

        ; Source Port = 69 (Big-Endian: 0x00, 0x45)
        XOR     A
        LD      (TX_BUF + 20), A
        LD      A, TFTP_SERVER_PORT
        LD      (TX_BUF + 21), A

        ; Destination Port = CLIENT_TID (Big-Endian)
        LD      A, (CLIENT_TID + 1)
        LD      (TX_BUF + 22), A
        LD      A, (CLIENT_TID)
        LD      (TX_BUF + 23), A

        ; UDP Length (Big-Endian)
        LD      A, H
        LD      (TX_BUF + 24), A
        LD      A, L
        LD      (TX_BUF + 25), A

        ; Clear UDP Checksum before computation
        XOR     A
        LD      (TX_BUF + 26), A
        LD      (TX_BUF + 27), A

        ; 2. Build 20-byte IPv4 Header at TX_BUF
        LD      BC, 20
        ADD     HL, BC          ; HL = Total IP Packet Length
        PUSH    HL

        LD      A, 45H          ; Version 4, IHL 5 (20 bytes)
        LD      (TX_BUF + 0), A
        XOR     A
        LD      (TX_BUF + 1), A
        LD      A, H
        LD      (TX_BUF + 2), A
        LD      A, L
        LD      (TX_BUF + 3), A

        XOR     A
        LD      (TX_BUF + 4), A
        LD      (TX_BUF + 5), A
        LD      (TX_BUF + 6), A
        LD      (TX_BUF + 7), A

        LD      A, 64           ; TTL = 64
        LD      (TX_BUF + 8), A
        LD      A, IP_PROTO_UDP ; Protocol = 17 (UDP)
        LD      (TX_BUF + 9), A
        XOR     A
        LD      (TX_BUF + 10), A
        LD      (TX_BUF + 11), A

        LD      HL, OUR_IP
        LD      DE, TX_BUF + 12
        LD      BC, 4
        LDIR
        LD      HL, CLIENT_IP
        LD      DE, TX_BUF + 16
        LD      BC, 4
        LDIR

        ; Compute IPv4 Header Checksum
        LD      HL, TX_BUF
        LD      BC, 20
        CALL    CALC_CSUM_LEN
        LD      A, D
        LD      (TX_BUF + 10), A
        LD      A, E
        LD      (TX_BUF + 11), A

        ; Compute UDP Checksum (Pseudo-header: SrcIP + DstIP + 0x0011 + UDPLen + UDP Segment)
        CALL    CALC_UDP_CSUM

        POP     BC              ; BC = Total IP Packet Length
        PUSH    BC
        LD      HL, TX_BUF
        CALL    SLIP_SEND
        POP     BC
        RET

; --- Calculate RFC 768 UDP Checksum and store at TX_BUF + 26..27 ---
CALC_UDP_CSUM:
        LD      HL, TX_BUF + 20
        LD      BC, (UDP_LEN_TMP)
        CALL    CALC_SUM_RAW    ; Returns un-complemented 16-bit sum in DE

        ; Add Pseudo-Header: Source IP (TX_BUF+12..15) and Dest IP (TX_BUF+16..19)
        LD      HL, TX_BUF + 12
        LD      B, 4
UDP_PH_IP_LP:
        LD      A, (HL)
        INC     HL
        LD      C, (HL)
        INC     HL
        PUSH    BC
        LD      B, A
        EX      DE, HL
        ADD     HL, BC
        JR      NC, UDP_PH_NC1
        INC     HL
UDP_PH_NC1:
        EX      DE, HL
        POP     BC
        DJNZ    UDP_PH_IP_LP

        ; Add Protocol (0x0011 = 17)
        LD      BC, IP_PROTO_UDP
        EX      DE, HL
        ADD     HL, BC
        JR      NC, UDP_PH_NC2
        INC     HL
UDP_PH_NC2:
        ; Add UDP Length (UDP_LEN_TMP)
        LD      BC, (UDP_LEN_TMP)
        ADD     HL, BC
        JR      NC, UDP_PH_NC3
        INC     HL
UDP_PH_NC3:
        ; One's complement result; if 0x0000, RFC 768 requires 0xFFFF
        LD      A, H
        CPL
        LD      D, A
        LD      A, L
        CPL
        LD      E, A
        OR      D
        JR      NZ, STORE_UDP_CSUM
        LD      DE, 0FFFFH
STORE_UDP_CSUM:
        LD      A, D
        LD      (TX_BUF + 26), A
        LD      A, E
        LD      (TX_BUF + 27), A
        RET

; ==============================================================================
; VERIFY_RX_CSUMS: Validate incoming IPv4 Header & UDP Segment Checksums
; Entry: RX_BUF = IPv4 packet, IX = Start of UDP header, (IP_HDR_LEN) = IHL4
; Exit:  Z = 1 -> Valid IPv4 + UDP checksums
;        Z = 0 -> Corrupted frame (logs 'C' and increments RX_CSUM_ERR)
; ==============================================================================
VERIFY_RX_CSUMS:
        ; 1. Verify IPv4 Header Checksum (one's complement sum over IHL4 == 0xFFFF)
        LD      HL, RX_BUF
        LD      A, (IP_HDR_LEN)
        LD      C, A
        LD      B, 0
        CALL    CALC_SUM_RAW    ; DE = 16-bit one's complement sum
        LD      A, D
        AND     E
        CP      0FFH            ; Valid IPv4 header sums to 0xFFFF
        JR      NZ, RX_CSUM_BAD

        ; Validate 8 <= UDP_Len <= (IP_Total_Len - IP_HDR_LEN)
        LD      A, (RX_BUF + 2)
        LD      H, A
        LD      A, (RX_BUF + 3)
        LD      L, A            ; HL = IP Total Length
        LD      A, (IP_HDR_LEN)
        LD      E, A
        LD      D, 0
        OR      A
        SBC     HL, DE          ; HL = Max valid UDP length
        JR      C, RX_CSUM_BAD

        LD      D, (IX+4)
        LD      E, (IX+5)       ; DE = UDP Length from header
        OR      A
        SBC     HL, DE          ; Max_UDP_Len - UDP_Len
        JR      C, RX_CSUM_BAD  ; Reject if UDP_Len > IP payload

        LD      A, D
        OR      A
        JR      NZ, UDP_LEN_OK
        LD      A, E
        CP      8
        JR      C, RX_CSUM_BAD  ; Reject if UDP_Len < 8
UDP_LEN_OK:

        ; 2. Check if sender populated UDP Checksum (IX+6..IX+7); 0x0000 = disabled
        LD      A, (IX+6)
        OR      (IX+7)
        RET     Z               ; Checksum is 0x0000 (optional in IPv4) -> accept

        ; 3. Sum UDP Header + Payload (length = Big-Endian UDP_Len at IX+4..IX+5)
        PUSH    IX
        POP     HL              ; HL = Start of UDP header
        LD      B, (IX+4)
        LD      C, (IX+5)       ; BC = UDP length
        CALL    CALC_SUM_RAW    ; DE = un-complemented sum of UDP segment

        ; 4. Add IPv4 Pseudo-Header: SrcIP (RX_BUF+12..15) + DstIP (RX_BUF+16..19)
        LD      HL, RX_BUF + 12
        LD      B, 4
RX_PH_IP_LP:
        LD      A, (HL)
        INC     HL
        LD      C, (HL)
        INC     HL
        PUSH    BC
        LD      B, A
        EX      DE, HL
        ADD     HL, BC
        JR      NC, RX_PH_NC1
        INC     HL
RX_PH_NC1:
        EX      DE, HL
        POP     BC
        DJNZ    RX_PH_IP_LP

        ; 5. Add Protocol (0x0011 = 17) and UDP Length (IX+4..IX+5)
        LD      BC, IP_PROTO_UDP
        EX      DE, HL
        ADD     HL, BC
        JR      NC, RX_PH_NC2
        INC     HL
RX_PH_NC2:
        LD      B, (IX+4)
        LD      C, (IX+5)
        ADD     HL, BC
        JR      NC, RX_PH_NC3
        INC     HL
RX_PH_NC3:
        ; Valid RFC 768 UDP packet + pseudo-header sums to 0xFFFF
        LD      A, H
        AND     L
        CP      0FFH
        RET     Z               ; Valid checksum -> Z = 1
RX_CSUM_BAD:
        LD      HL, RX_CSUM_ERR
        INC     (HL)            ; Count corrupted frames for transfer summary
        LD      HL, MSG_CSUM_ERR ; Print 'C' inline so corruption is visible
        LD      A, SVC_DSPLY
        RST     28H
        OR      1               ; Force Z = 0 (invalid)
        RET

; ==============================================================================
; ICMP ECHO (PING) SERVER HANDLER
; ==============================================================================
HANDLE_ICMP:
        ; HL = Start of ICMP Header (RX_BUF + IP_HDR_LEN)
        LD      A, (IP_HDR_LEN)
        LD      C, A
        LD      B, 0
        LD      HL, RX_BUF
        ADD     HL, BC

        ; Check ICMP Type == 8 (Echo Request) and Code == 0
        LD      A, (HL)
        CP      ICMP_ECHO_REQ
        RET     NZ
        INC     HL
        LD      A, (HL)
        OR      A
        RET     NZ
        DEC     HL

        ; Set ICMP Type = 0 (Echo Reply) and clear checksum
        LD      (HL), ICMP_ECHO_REPLY
        INC     HL
        INC     HL
        XOR     A
        LD      (HL), A
        INC     HL
        LD      (HL), A
        DEC     HL
        DEC     HL
        DEC     HL

        ; Compute ICMP Message Length = IP_Total_Len - IP_Header_Len
        PUSH    HL
        LD      A, (RX_BUF + 2)
        LD      D, A
        LD      A, (RX_BUF + 3)
        LD      E, A
        EX      DE, HL
        OR      A
        SBC     HL, BC
        LD      B, H
        LD      C, L
        POP     HL

        ; Calculate 16-bit One's Complement Checksum over ICMP message
        PUSH    HL
        CALL    CALC_CSUM_LEN
        POP     HL
        INC     HL
        INC     HL
        LD      (HL), D
        INC     HL
        LD      (HL), E

        ; Swap Source IP and Destination IP
        LD      HL, RX_BUF + 12
        LD      DE, TEMP_IP
        LD      BC, 4
        LDIR

        LD      HL, OUR_IP
        LD      DE, RX_BUF + 12
        LD      BC, 4
        LDIR

        LD      HL, TEMP_IP
        LD      DE, RX_BUF + 16
        LD      BC, 4
        LDIR

        ; Recompute IPv4 Header Checksum
        XOR     A
        LD      (RX_BUF + 10), A
        LD      (RX_BUF + 11), A
        LD      HL, RX_BUF
        LD      A, (IP_HDR_LEN)
        LD      C, A
        LD      B, 0
        CALL    CALC_CSUM_LEN
        LD      A, D
        LD      (RX_BUF + 10), A
        LD      A, E
        LD      (RX_BUF + 11), A

        ; Print "[PING] Echo Reply -> <CLIENT_IP>" when idle, or '!' during file transfer
        LD      A, (SRV_STATE)
        OR      A
        JR      NZ, PING_INLINE_DOT

        LD      HL, MSG_PING_HDR
        LD      A, SVC_DSPLY
        RST     28H
        LD      HL, TEMP_IP
        CALL    PRINT_IP
        LD      HL, MSG_CRLF
        LD      A, SVC_DSPLY
        RST     28H
        JR      SEND_PING_FRAME

PING_INLINE_DOT:
        LD      HL, MSG_PING_TX
        LD      A, SVC_DSPLY
        RST     28H

SEND_PING_FRAME:
        ; Transmit ICMP Echo Reply over SLIP
        LD      A, (RX_BUF + 2)
        LD      B, A
        LD      A, (RX_BUF + 3)
        LD      C, A
        LD      HL, RX_BUF
        JP      SLIP_SEND

; ==============================================================================
; STATUS & PROGRESS DISPLAY HELPERS
; ==============================================================================
PRINT_TRANSFER_SUMMARY:
        LD      HL, MSG_OK_PRE
        LD      A, SVC_DSPLY
        RST     28H

        LD      HL, (BLK_COUNT)
        CALL    PRINT_DEC16

        LD      HL, MSG_BLKS_MID
        LD      A, SVC_DSPLY
        RST     28H

        LD      HL, (TOTAL_BYTES + 2)
        LD      A, H
        OR      L
        JR      NZ, PRINT_LARGE_KB

        LD      HL, (TOTAL_BYTES)
        CALL    PRINT_DEC16
        LD      HL, MSG_BYTES_END
        LD      A, SVC_DSPLY
        RST     28H
        JR      CHECK_UART_SUMMARY

PRINT_LARGE_KB:
        LD      HL, (TOTAL_BYTES)
        LD      DE, (TOTAL_BYTES + 2)
        LD      B, 10
SHR10_LP:
        SRL     D
        RR      E
        RR      H
        RR      L
        DJNZ    SHR10_LP
        CALL    PRINT_DEC16
        LD      HL, MSG_KB_END
        LD      A, SVC_DSPLY
        RST     28H

CHECK_UART_SUMMARY:
        ; Fetch and clear URX_ERR
        LD      A, (URX_ERR)
        LD      B, A
        XOR     A
        LD      (URX_ERR), A
        LD      A, (RX_CSUM_ERR)
        LD      C, A
        XOR     A
        LD      (RX_CSUM_ERR), A

        LD A, B
        OR C
        JR      Z, SUMMARY_DONE ; No UART/buffer/checksum errors -> newline

        PUSH BC
        LD      HL, MSG_UART_WARN
        LD      A, SVC_DSPLY
        RST     28H
        POP     BC

        BIT     7, B            ; Bit 7 = Software ring buffer full
        JR      Z, CHK_ERR_OVR
        PUSH    BC
        LD      HL, MSG_ERR_BUF
        LD      A, SVC_DSPLY
        RST     28H
        POP     BC

CHK_ERR_OVR:
        BIT     5, B            ; Bit 5 = SIO Rx Overrun Error (RR1 bit 5)
        JR      Z, CHK_ERR_FRM
        PUSH    BC
        LD      HL, MSG_ERR_OVR
        LD      A, SVC_DSPLY
        RST     28H
        POP     BC

CHK_ERR_FRM:
        BIT     6, B            ; Bit 6 = SIO CRC/Framing Error (RR1 bit 6)
        JR      Z, CHK_ERR_PAR
        PUSH    BC
        LD      HL, MSG_ERR_FRM
        LD      A, SVC_DSPLY
        RST     28H
        POP     BC

CHK_ERR_PAR:
        BIT     4, B            ; Bit 4 = SIO Parity Error (RR1 bit 4)
        JR      Z, CHK_ERR_CSUM
        PUSH    BC
        LD      HL, MSG_ERR_PAR
        LD      A, SVC_DSPLY
        RST     28H
        POP     BC
CHK_ERR_CSUM:
        LD      A, C            ; C = RX_CSUM_ERR count
        OR      A
        JR      Z, END_UART_WARN
        LD      HL, MSG_ERR_CSUM
        LD      A, SVC_DSPLY
        RST     28H
        LD      L, C
        LD      H, 0
        CALL    PRINT_DEC16
END_UART_WARN:
       LD      HL, MSG_ERR_END  ; Prints ']' + 0DH newline
       LD      A, SVC_DSPLY
       RST     28H
       RET

SUMMARY_DONE:
        LD      HL, MSG_CRLF
        LD      A, SVC_DSPLY
        RST     28H
        RET

PRINT_IP:
        PUSH    HL
        LD      E, (HL)
        LD      D, 0
        EX      DE, HL
        CALL    PRINT_DEC16
        CALL    PRINT_DOT_CHAR

        POP     HL
        INC     HL
        PUSH    HL
        LD      E, (HL)
        LD      D, 0
        EX      DE, HL
        CALL    PRINT_DEC16
        CALL    PRINT_DOT_CHAR

        POP     HL
        INC     HL
        PUSH    HL
        LD      E, (HL)
        LD      D, 0
        EX      DE, HL
        CALL    PRINT_DEC16
        CALL    PRINT_DOT_CHAR

        POP     HL
        INC     HL
        LD      E, (HL)
        LD      D, 0
        EX      DE, HL
        CALL    PRINT_DEC16
        RET

PRINT_DOT_CHAR:
        LD      HL, MSG_DOT
        LD      A, SVC_DSPLY
        RST     28H
        RET

PRINT_DEC16:
        LD      DE, NUM_STR_BUF
        LD      BC, -10000
        CALL    DEC16_DIGIT
        LD      BC, -1000
        CALL    DEC16_DIGIT
        LD      BC, -100
        CALL    DEC16_DIGIT
        LD      BC, -10
        CALL    DEC16_DIGIT
        LD      A, L
        ADD     A, '0'
        LD      (DE), A
        INC     DE
        LD      A, 03H
        LD      (DE), A

        LD      HL, NUM_STR_BUF
STRIP_ZERO_LP:
        LD      A, (HL)
        CP      '0'
        JR      NZ, PRINT_NUM_STR
        INC     HL
        LD      A, (HL)
        CP      03H
        JR      NZ, STRIP_ZERO_LP
        DEC     HL

PRINT_NUM_STR:
        LD      A, SVC_DSPLY
        RST     28H
        RET

DEC16_DIGIT:
        LD      A, '0' - 1
DEC16_SUB_LP:
        INC     A
        ADD     HL, BC
        JR      C, DEC16_SUB_LP
        SBC     HL, BC
        LD      (DE), A
        INC     DE
        RET

ADD_TOTAL_BYTES:
        LD      HL, (TOTAL_BYTES)
        ADD     HL, BC
        LD      (TOTAL_BYTES), HL
        RET     NC
        LD      HL, (TOTAL_BYTES + 2)
        INC     HL
        LD      (TOTAL_BYTES + 2), HL
        RET

; ==============================================================================
; IP ADDRESS & SUBNET MASK VALIDATION
; ==============================================================================
CHECK_DEST_IP:
        ; 1. Exact match against OUR_IP (192.168.7.1)
        LD      HL, RX_BUF + 16
        LD      DE, OUR_IP
        CALL    CMP_4BYTES
        RET     Z

        ; 2. Check subnet-directed broadcast using NETMASK (255.255.255.0)
        LD      B, 4
        LD      HL, RX_BUF + 16
        LD      DE, OUR_IP
        LD      IX, NETMASK
BCAST_LP:
        LD      A, (HL)
        AND     (IX+0)
        LD      C, A
        LD      A, (DE)
        AND     (IX+0)
        CP      C
        RET     NZ

        LD      A, (HL)
        OR      (IX+0)
        CP      0FFH
        RET     NZ

        INC     HL
        INC     DE
        INC     IX
        DJNZ    BCAST_LP
        XOR     A
        RET

; ==============================================================================
; CLEANUP & EXIT ROUTINES
; ==============================================================================
ABORT_TRANSFER:
        LD      A, (SRV_STATE)
        OR      A
        RET     Z
        LD      DE, FCB
        LD      A, SVC_CLOSE
        RST     28H
        XOR     A
        LD      (SRV_STATE), A
        RET

RESTORE_RS232:
        DI
        ; 1. Disable Z80-SIO Channel A interrupts & drop DTR/RTS
        LD      A, 1
        OUT     (SIO_A_CTRL), A
        XOR     A               ; WR1 = 0 (all SIO Ch A interrupts disabled)
        OUT     (SIO_A_CTRL), A
        LD      A, 5
        OUT     (SIO_A_CTRL), A
        LD      A, 01101000B    ; WR5: DTR=0, 8 bits, Tx Enable, RTS=0
        OUT     (SIO_A_CTRL), A
        ; 2. Restore original Z80-SIO IM 2 Interrupt Vector in WR2 (Channel B)
        LD      A, 2
        OUT     (SIO_B_CTRL), A
        LD      A, (OLD_SIO_VEC)
        OUT     (SIO_B_CTRL), A
        ; 3. Restore original IM 2 table entry at (I * 256 + OLD_SIO_VEC)
        LD      A, I
        LD      H, A
        LD      A, (OLD_SIO_VEC)
        LD      L, A
        LD      DE, (OLD_VEC)
        LD      (HL), E
        INC     HL
        LD      (HL), D
        ; 4. Flush any stale received bytes from SIO Channel A FIFO
        IN      A, (SIO_A_DATA)
        IN      A, (SIO_A_DATA)
        IN      A, (SIO_A_DATA)
        EI
        RET

EXIT_SERVER:
        CALL    ABORT_TRANSFER
        CALL    RESTORE_RS232
        LD      HL, MSG_CRLF
        LD      A, SVC_DSPLY
        RST     28H
        LD      HL, MSG_EXIT
        LD      A, SVC_DSPLY
        RST     28H
        LD      HL, 0
        LD      A, SVC_EXIT
        RST     28H

; ==============================================================================
; GENERIC 16-BIT ONE'S COMPLEMENT CHECKSUM
; ==============================================================================
CALC_CSUM_LEN:
        CALL    CALC_SUM_RAW
        LD      A, D
        CPL
        LD      D, A
        LD      A, E
        CPL
        LD      E, A
        RET

CALC_SUM_RAW:
        LD      DE, 0
CSUM_WORD_LP:
        LD      A, B
        OR      C
        RET     Z

        LD      A, B
        OR      A
        JR      NZ, CSUM_TWO_BYTES
        LD      A, C
        CP      1
        JR      NZ, CSUM_TWO_BYTES

        LD      A, (HL)
        PUSH    BC
        LD      B, A
        LD      C, 0
        EX      DE, HL
        ADD     HL, BC
        JR      NC, CSUM_ODD_NC
        INC     HL
CSUM_ODD_NC:
        EX      DE, HL
        POP     BC
        RET

CSUM_TWO_BYTES:
        LD      A, (HL)
        INC     HL
        DEC     BC
        PUSH    BC
        LD      B, A
        LD      C, (HL)
        INC     HL
        EX      DE, HL
        ADD     HL, BC
        JR      NC, CSUM_EVEN_NC
        INC     HL
CSUM_EVEN_NC:
        EX      DE, HL
        POP     BC
        DEC     BC
        JR      CSUM_WORD_LP

; ==============================================================================
; SLIP FRAMING & TIMEOUT-AWARE RS-232 DRIVER
; ==============================================================================
SLIP_SEND:
        LD      A, SLIP_END
        CALL    RS232_TX
SLIP_TX_LP:
        LD      A, (HL)
        CP      SLIP_END
        JR      Z, TX_ESC_END
        CP      SLIP_ESC
        JR      Z, TX_ESC_ESC
        CALL    RS232_TX
        JR      SLIP_TX_NX
TX_ESC_END:
        LD      A, SLIP_ESC
        CALL    RS232_TX
        LD      A, SLIP_ESC_END
        CALL    RS232_TX
        JR      SLIP_TX_NX
TX_ESC_ESC:
        LD      A, SLIP_ESC
        CALL    RS232_TX
        LD      A, SLIP_ESC_ESC
        CALL    RS232_TX
SLIP_TX_NX:
        INC     HL
        DEC     BC
        LD      A, B
        OR      C
        JR      NZ, SLIP_TX_LP
        LD      A, SLIP_END
        JP      RS232_TX

; ==============================================================================
; SLIP_RECV: Receive one SLIP-framed IP packet into RX_BUF
; Exit: Carry = 0 -> Valid frame received, byte length in BC (1..600)
;       Carry = 1 -> Timeout occurred before complete SLIP_END frame arrived
; ==============================================================================
SLIP_RECV:
        LD      HL, RX_BUF
        LD      BC, 0

SLIP_RX_LP:
        CALL    RS232_RX_TO     ; Returns Carry = 1 on timeout, byte in A & D
        RET     C               ; Return timeout to MAIN_LOOP (discards partial frame)

        CP      SLIP_END
        JR      Z, RX_DONE
        CP      SLIP_ESC
        JR      Z, RX_ESC

STORE_B:
        ; Guard against buffer overflow (> 600 bytes)
        LD      A, B
        CP      2
        JR      C, DO_STORE_B
        LD      A, C
        CP      58H             ; 0x0258 = 600 bytes max
        JR      NC, SLIP_RX_LP
DO_STORE_B:
        LD      (HL), D
        INC     HL
        INC     BC
        JR      SLIP_RX_LP

RX_ESC:
        CALL    RS232_RX_TO
        RET     C               ; Return timeout if sender stalled mid-escape
        CP      SLIP_ESC_END
        JR      Z, UNESC_END
        CP      SLIP_ESC_ESC
        JR      Z, UNESC_ESC
        CP      SLIP_END
        JR      Z, RX_DONE
        JR      STORE_B
UNESC_END:
        LD      D, SLIP_END
        JR      STORE_B
UNESC_ESC:
        LD      D, SLIP_ESC
        JR      STORE_B

RX_DONE:
        LD      A, B
        OR      C
        JR      Z, SLIP_RX_LP   ; Ignore empty/leading SLIP_END delimiters
        OR      A               ; Clear Carry = valid frame received
        RET

; ==============================================================================
; INIT_RS232: Configure Model II Z80-CTC Ch 0 (9600 baud) & Z80-SIO Ch A (8N1)
; Hooks Z80 IM 2 vector table using the existing OS I-register and SIO WR2.
; ==============================================================================
INIT_RS232:
        DI                      ; Critical section while modifying vectors/ports

        ; 1. Reset 16-bit ring buffer pointers and error flags
        LD      HL, 0
        LD      (URX_HEAD), HL
        LD      (URX_TAIL), HL
        XOR     A
        LD      (URX_ERR), A

        ; 2. Program Z80-CTC Channel 0 (Port 0F0H) for 9600 baud (x16 SIO clock)
        ;    Model II CTC clock input = 2.0 MHz; 2,000,000 / (16 * 13) = 9615 baud
        LD      A, 01000111B    ; Counter mode, falling edge, time constant follows, reset
        OUT     (CTC_CH0), A
        LD      A, 13           ; Time constant = 13 -> 153.8 kHz (9600 * 16)
        OUT     (CTC_CH0), A
        LD      A, 01000111B    ; Counter mode, falling edge, time constant follows, reset
        OUT     (CTC_CH1), A
        LD      A, 13           ; Time constant = 13 -> 153.8 kHz (9600 * 16)
        OUT     (CTC_CH1), A

        ; 3. Read existing SIO WR2 interrupt vector (via Channel B RR2)
        LD      A, 2
        OUT     (SIO_B_CTRL), A
        IN      A, (SIO_B_CTRL)
        AND     0F0H            ; Mask base vector (SIO modifies bits 1..3 per source)
        LD      (OLD_SIO_VEC), A

        ; 4. Save & hook IM 2 vector slots in the LS-DOS IM 2 table (I * 256 + vec)
        ;    In Status-Affects-Vector mode (WR1 bit 2 = 1), SIO Ch A supplies:
        ;      +0CH (bits 3..1 = 110) -> Ch A Receive Character Available
        ;      +0EH (bits 3..1 = 111) -> Ch A Special Receive Condition (Err/Ovr)
        LD      A, I
        LD      H, A
        LD      A, (OLD_SIO_VEC)
        ADD     A, 0CH          ; Offset for Ch A Rx Character Available
        LD      L, A
        LD      E, (HL)
        INC     HL
        LD      D, (HL)
        DEC     HL
        LD      (OLD_VEC), DE   ; Save original OS handler for Ch A Rx
        LD      DE, URX_ISR
        LD      (HL), E
        INC     HL
        LD      (HL), D         ; Install URX_ISR for Ch A Rx Available
        ; Also point Ch A Special Receive Condition (+0EH) to URX_ERR_ISR
        INC     HL
        LD      E, (HL)
        INC     HL
        LD      D, (HL)
        DEC     HL
        LD      (OLD_ERR_VEC), DE
        LD      DE, URX_ERR_ISR
        LD      (HL), E
        INC     HL
        LD      (HL), D

        ; 5. Reset and configure Z80-SIO Channel A (Port 0F6H)
        LD      A, 00011000B    ; WR0: Channel Reset
        OUT     (SIO_A_CTRL), A
        LD      A, 4            ; Select WR4
        OUT     (SIO_A_CTRL), A
        LD      A, 01000100B    ; WR4: x16 clock mode, 1 stop bit, no parity
        OUT     (SIO_A_CTRL), A
        LD      A, 3            ; Select WR3
        OUT     (SIO_A_CTRL), A
        LD      A, 11000001B    ; WR3: 8 Rx bits/char, Auto Enables off, Rx Enable
        OUT     (SIO_A_CTRL), A
        LD      A, 5            ; Select WR5
        OUT     (SIO_A_CTRL), A
        LD      A, 11101010B    ; WR5: DTR=1, 8 Tx bits/char, Tx Enable, RTS=1
        OUT     (SIO_A_CTRL), A
        ; Enable Status-Affects-Vector in Channel B WR1 so Ch A uses +0CH/+0EH
        LD      A, 1
        OUT     (SIO_B_CTRL), A
        LD      A, 00000100B    ; WR1 (Ch B): Status affects vector
        OUT     (SIO_B_CTRL), A
        ; Flush 3-byte SIO Rx FIFO before arming interrupts
        IN      A, (SIO_A_DATA)
        IN      A, (SIO_A_DATA)
        IN      A, (SIO_A_DATA)

        ; 6. Arm Z80-SIO Channel A Receive Interrupts (Int on All Rx Chars)
        LD      A, 1
        OUT     (SIO_A_CTRL), A
        LD      A, 00010000B    ; WR1: Int on all Rx chars (parity does not affect vector)
        OUT     (SIO_A_CTRL), A
        IM      2               ; Ensure Z80 Interrupt Mode 2 is active
        EI
        RET

; ==============================================================================
; TX_PUT: Polled transmit helper (waits for Transmitter Holding Register Empty)
; ==============================================================================
RS232_TX:
        PUSH    AF
TX_WT:
        IN      A, (SIO_A_CTRL) ; Read SIO Channel A RR0
        BIT     2, A            ; Bit 2 = Tx Buffer Empty?
        JR      Z, TX_WT        ; Wait until ready
        POP     AF
        OUT     (SIO_A_DATA), A
        RET

; ==============================================================================
; RS232_RX_TO: Receive 1 byte into A (and D) with timeout via TIMER$ pointer
; Exit: Carry = 0 -> Byte received in A and D
;       Carry = 1 -> Timed out waiting for byte
; ==============================================================================
RS232_RX_TO:
        LD      A, (TIMER_VALID)
        OR      A
        JR      Z, RX_SOFTWARE_TO

        ; Use live DOS TIMER$ byte (002CH on Model II)
        LD      A, (SRV_STATE)
        OR      A
        LD      A, 12           ; ~0.4s poll timeout when idle (30 Hz)
        JR      Z, SET_HW_TO
        LD      A, 90           ; ~3.0s timeout during active disk transfer (30 Hz)
SET_HW_TO:
        LD      E, A
        PUSH    HL
        LD      HL, (TIMER_ADDR)
        LD      A, (HL)
        ADD     A, E
        LD      E, A
RX_WT_HW:
        CALL    URX_GET
        JR      NZ, RX_READY_HW
        LD      A, (HL)
        CP      E
        JR      NZ, RX_WT_HW
        POP     HL
        SCF                     ; Set Carry = Timeout
        RET
RX_READY_HW:
        POP     HL
        LD      D, A
        OR      A               ; Clear Carry = Byte received
        RET

; --- Fallback calibrated software loop timeout if clock IRQ is disabled ---
RX_SOFTWARE_TO:
        PUSH    BC
        LD      A, (SRV_STATE)
        OR      A
        LD      BC, 6000        ; Short idle poll (scaled for 4.00 MHz)
        JR      Z, RX_WT_SW
        LD      BC, 65535       ; Long active transfer poll
RX_WT_SW:
        CALL    URX_GET
        JR      NZ, RX_READY_SW
        DEC     BC
        LD      A, B
        OR      C
        JR      NZ, RX_WT_SW
        POP     BC
        SCF
        RET
RX_READY_SW:
        POP     BC
        LD      D, A
        OR      A
        RET

; ==============================================================================
; URX_GET: Non-blocking read from 1024-byte ring buffer
; Exit: Z = 1 -> Buffer empty (A = 0)
;       Z = 0 -> Byte retrieved in A
; ==============================================================================
URX_GET:
        PUSH    BC
        PUSH    HL
        PUSH    DE
        LD      HL, (URX_TAIL)  ; HL = current read offset (0..1023)
        LD      DE, (URX_HEAD)  ; DE = current write offset (0..1023)
        OR      A
        SBC     HL, DE          ; Tail == Head?
        JR      Z, GET_MT       ; Yes -> buffer is empty

        ADD     HL, DE          ; Restore HL = URX_TAIL
        LD      DE, URX_BUF
        ADD     HL, DE          ; HL = &URX_BUF[tail]
        LD      C, (HL)         ; Fetch byte from buffer

        ; Advance tail pointer: (URX_TAIL + 1) & 03FFH
        OR      A
        SBC     HL,DE
        INC     HL
        LD      A, H
        AND     03H             ; Wrap at 1024 bytes
        LD      H, A
        LD      (URX_TAIL), HL

        POP     DE
        POP     HL
        XOR     A
        INC     A               ; Force Z = 0 (character available)
        LD      A, C            ; Return byte in A
        POP     BC
        RET

GET_MT:
        POP     DE
        POP     HL
        XOR     A               ; Force Z = 1 (buffer empty), A = 0
        POP     BC
        RET

; ==============================================================================
; URX_ISR: Z80-SIO Channel A Receive Interrupt Service Routine (IM 2)
; Uses 1024-byte (4-page) ring buffer so full TFTP packets buffer during disk I/O
; ==============================================================================
URX_ISR:
        PUSH    AF
        PUSH    HL
        PUSH    DE
        ; Check SIO Read Register 1 for Overrun (bit 5), Framing (bit 6), Parity (bit 4)
        LD      A, 1
        OUT     (SIO_A_CTRL), A
        IN      A, (SIO_A_CTRL)
        AND     01110000B       ; Mask bits 6 (FRM), 5 (OVR), 4 (PAR)
        JR      Z, ISR_RD
        LD      (URX_ERR), A    ; Latch error flags for transfer summary
        LD      A, 00110000B    ; WR0: Error Reset command (clears SIO error latches)
        OUT     (SIO_A_CTRL), A
ISR_RD:
        IN      A, (SIO_A_DATA) ; Read byte (clears SIO Rx IRQ)
        LD      HL, (URX_HEAD)  ; HL = current write offset (0..1023)
        LD      DE, URX_BUF
        ADD     HL, DE          ; HL = &URX_BUF[head]
        LD      (HL), A         ; Store byte in ring buffer
        ; Advance head pointer: (URX_HEAD + 1) & 03FFH
        OR      A
        SBC     HL, DE
        INC     HL
        LD      A, H
        AND     03H             ; Wrap at 1024 bytes (0x0400 -> 0x0000)
        LD      H, A
        ; Check if next head would collide with tail (buffer full)
        LD      DE, (URX_TAIL)
        OR      A
        SBC     HL, DE
        JR      Z, ISR_OVF      ; Collision -> drop byte and flag overflow
        ADD     HL, DE
        LD      (URX_HEAD), HL
        JR      ISR_DONE
ISR_OVF:
        LD      HL, URX_ERR
        SET     7, (HL)         ; Set bit 7 of URX_ERR to flag software buffer full
ISR_DONE:
        POP     DE
        POP     HL
        POP     AF
        EI
        RETI                    ; RETI required to reset Z80-SIO daisy-chain IEO!

; --- Special Receive Condition ISR (+0EH): reads RR1, resets error, drains byte ---
URX_ERR_ISR:
        JR      URX_ISR

CMP_4BYTES:
        LD      B, 4
CMP_LP:
        LD      A, (DE)
        CP      (HL)
        RET     NZ
        INC     HL
        INC     DE
        DJNZ    CMP_LP
        RET

; ==============================================================================
; NETWORK CONFIGURATION, MESSAGES & BUFFERS
; ==============================================================================
OUR_IP:        DB 192, 168, 137, 1   ; TRS-80 Server IP Address
NETMASK:       DB 255, 255, 255, 0   ; Subnet Mask (/24)

MSG_USAGE:     DB 'Usage: TFTPSRV [:0..7 | -D :0..7]', 0DH
MSG_BANNER:    DB '=== TRS-80 Model II TFTP & ICMP Ping Server (SLIP/IRQ) ===', 0DH
MSG_NETCFG:    DB 'IP: 192.168.7.1  Mask: 255.255.255.0  UART: 9600 8N1', 0DH
MSG_DRVCFG:    DB 'Target Drive: '
MSG_DRV_SPEC:  DB 'Default', 0DH
MSG_LISTEN:    DB 'Listening on UDP Port 69 & ICMP (BREAK/ESC to exit)...', 0DH

MSG_PING_HDR:  DB '[PING] Echo Reply -> ', 03H
MSG_PING_TX:   DB '!', 03H
MSG_CRLF:      DB 0DH

MSG_RRQ_TAG:   DB '[GET]  ', 03H
MSG_WRQ_TAG:   DB '[PUT]  ', 03H
MSG_ARROW:     DB ' -> ', 03H
MSG_DOT:       DB '.', 03H
MSG_RETRY:     DB 'R', 03H
MSG_CSUM_ERR:  DB 'C', 03H
MSG_OK_PRE:    DB ' OK (', 03H
MSG_BLKS_MID:  DB ' blks, ', 03H
MSG_BYTES_END: DB ' bytes)', 03H
MSG_KB_END:    DB ' KB)', 03H
MSG_UART_WARN: DB ' [ERR:', 03H
MSG_ERR_BUF:   DB ' BUF', 03H
MSG_ERR_OVR:   DB ' OVR', 03H
MSG_ERR_FRM:   DB ' FRM', 03H
MSG_ERR_PAR:   DB ' PAR', 03H
MSG_ERR_CSUM:  DB ' CSUM:', 03H
MSG_ERR_END:   DB ']', 0DH

MSG_ERR_FNF:   DB 'ERROR: File not found', 0DH
MSG_ERR_ACC:   DB 'ERROR: Cannot open/create file', 0DH
MSG_ERR_DISK:  DB 'ERROR: Disk full / write error', 0DH
MSG_TIMEOUT:   DB 'ERROR: Transfer timed out (max retries)', 0DH
MSG_CLI_ERR:   DB 'ERROR: Client aborted transfer', 0DH
MSG_EXIT:      DB 'Server stopped.', 0DH

ERR_STR_FNF:   DB 'File not found', 0
ERR_STR_ACC:   DB 'Access violation', 0
ERR_STR_DISK:  DB 'Disk full', 0
ERR_STR_ILL:   DB 'Illegal TFTP operation', 0

; --- Server State & Variables ---
TARGET_DRIVE:  DB 0FFH               ; 0FFH = Default DOS drive, else ASCII '0'..'7'
HAS_DRV_SPEC:  DB 0                  ; 1 if client filename already specified ':d'

TIMER_ADDR:    DW 4288H              ; Active TIMER$ address (002CH)
TIMER_VALID:   DB 1                  ; 1 = live TIMER$ IRQ verified, 0 = loop fallback

SRV_STATE:     DB 0                  ; 0=Idle, 1=RRQ, 2=WRQ
RETRY_CNT:     DB 0
EOF_FLAG:      DB 0
IP_HDR_LEN:    DB 20
TEMP_IP:       DS 4
CLIENT_IP:     DS 4
CLIENT_TID:    DW 0
CUR_BLOCK:     DW 1
LAST_ACK_BLK:  DW 0
LAST_TX_LEN:   DW 0
UDP_LEN_TMP:   DW 0
BLK_COUNT:     DW 0
URX_ERR:       DB 0                  ; Bit 7=SW Overflow, 6=Framing, 5=Overrun, 4=Parity
RX_CSUM_ERR:   DB 0                  ; Count of incoming packets dropped due to bad checksum
TOTAL_BYTES:   DS 4                  ; 32-bit transferred byte counter
NUM_STR_BUF:   DS 8

DOS_FN_BUF:    DS 32
DOS_FN_DISP:   DS 32
FCB:           DS 32                 ; LS-DOS File Control Block
FCB_BUF:       DS 256                ; 256-byte Disk Sector Buffer
TX_BUF:        DS 600                ; Outgoing buffer (20 IP + 8 UDP + 4 TFTP + 512 Data)
RX_BUF:        DS 600                ; Incoming buffer (20 IP + 8 UDP + 4 TFTP + 512 Data)
OLD_SIO_VEC:   DS 1                  ; Saved Z80-SIO WR2 base vector
OLD_VEC:       DS 2                  ; Saved IM 2 vector for SIO Ch A Rx Available
OLD_ERR_VEC:   DS 2                  ; Saved IM 2 vector for SIO Ch A Special Rx Cond
URX_HEAD:      DW 0                  ; 16-bit write index (0..1023, modified only by ISR)
URX_TAIL:      DW 0                  ; 16-bit read index (0..1023, modified only by URX_GET)
URX_BUF:       DS 1024               ; 1024-byte (4-page) circular receive buffer

        END     START
