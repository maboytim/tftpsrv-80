#define _CRT_SECURE_NO_WARNINGS
#include <windows.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* SLIP constants (RFC 1055) */
#define SLIP_END     0xC0
#define SLIP_ESC     0xDB
#define SLIP_ESC_END 0xDC
#define SLIP_ESC_ESC 0xDD

/* IPv4 Protocol Numbers */
#define IP_PROTO_ICMP 1
#define IP_PROTO_UDP  17

/* ICMP constants (RFC 792) */
#define ICMP_ECHO_REPLY   0
#define ICMP_ECHO_REQUEST 8

/* TFTP constants (RFC 1350) */
#define OP_RRQ       1
#define OP_WRQ       2
#define OP_DATA      3
#define OP_ACK       4
#define OP_ERROR     5

#define TFTP_PORT    69
#define BLOCK_SIZE   512
#define MAX_IP_PKT   1500
#define MAX_SLIP_BUF (MAX_IP_PKT * 2 + 4)

typedef struct {
    HANDLE hCom;
    DWORD timeout_ms;
    uint8_t rx_buf[MAX_IP_PKT];
    size_t rx_len;
    int escaped;
    int overflow;
} SlipPort;

typedef struct {
    SlipPort *slip;
    uint32_t src_ip; /* network byte order */
    uint32_t dst_ip; /* network byte order */
    uint16_t ip_id;
} RawNet;

/* --- Endianness & IP Parsing Helpers (no Winsock required) --- */

static uint16_t read_be16(const uint8_t *p) {
    return (uint16_t)(((uint16_t)p[0] << 8) | p[1]);
}

static void write_be16(uint8_t *p, uint16_t v) {
    p[0] = (uint8_t)(v >> 8);
    p[1] = (uint8_t)(v & 0xFF);
}

static int parse_ipv4(const char *str, uint32_t *out_be) {
    unsigned int a, b, c, d;
    char extra;
    if (sscanf(str, "%u.%u.%u.%u%c", &a, &b, &c, &d, &extra) != 4) {
        return 0;
    }
    if (a > 255 || b > 255 || c > 255 || d > 255) {
        return 0;
    }
    uint8_t *bytes = (uint8_t *)out_be;
    bytes[0] = (uint8_t)a;
    bytes[1] = (uint8_t)b;
    bytes[2] = (uint8_t)c;
    bytes[3] = (uint8_t)d;
    return 1;
}

static uint16_t inet_checksum(const uint8_t *data, size_t len) {
    uint32_t sum = 0;
    while (len > 1) {
        sum += read_be16(data);
        data += 2;
        len -= 2;
    }
    if (len == 1) {
        sum += (uint16_t)((uint16_t)data[0] << 8);
    }
    while (sum >> 16) {
        sum = (sum & 0xFFFF) + (sum >> 16);
    }
    return (uint16_t)(~sum);
}

/* --- Win32 Serial / SLIP Layer --- */

static int slip_open(SlipPort *sp, const char *com_name, DWORD baud, DWORD timeout_ms) {
    char dev_path[64];
    memset(sp, 0, sizeof(*sp));
    sp->timeout_ms = timeout_ms;

    /* Prefix with \\.\ so COM10+ works reliably on Windows */
    if (strncmp(com_name, "\\\\.\\", 4) == 0) {
        snprintf(dev_path, sizeof(dev_path), "%s", com_name);
    } else {
        snprintf(dev_path, sizeof(dev_path), "\\\\.\\%s", com_name);
    }

    sp->hCom = CreateFileA(
        dev_path,
        GENERIC_READ | GENERIC_WRITE,
        0,
        NULL,
        OPEN_EXISTING,
        0,
        NULL
    );
    if (sp->hCom == INVALID_HANDLE_VALUE) {
        fprintf(stderr, "Failed to open %s (Win32 error %lu)\n", com_name, GetLastError());
        return 0;
    }

    SetupComm(sp->hCom, 4096, 4096);

    DCB dcb;
    memset(&dcb, 0, sizeof(dcb));
    dcb.DCBlength = sizeof(dcb);
    if (!GetCommState(sp->hCom, &dcb)) {
        CloseHandle(sp->hCom);
        return 0;
    }

    dcb.BaudRate = baud;
    dcb.ByteSize = 8;
    dcb.Parity = NOPARITY;
    dcb.StopBits = ONESTOPBIT;
    dcb.fBinary = TRUE;
    dcb.fParity = FALSE;
    dcb.fOutxCtsFlow = FALSE;
    dcb.fOutxDsrFlow = FALSE;
    dcb.fDtrControl = DTR_CONTROL_ENABLE;
    dcb.fRtsControl = RTS_CONTROL_ENABLE;
    dcb.fOutX = FALSE;
    dcb.fInX = FALSE;

    if (!SetCommState(sp->hCom, &dcb)) {
        fprintf(stderr, "SetCommState failed (Win32 error %lu)\n", GetLastError());
        CloseHandle(sp->hCom);
        return 0;
    }

    /* Short read interval so polling loop stays responsive to overall deadline */
    COMMTIMEOUTS timeouts;
    memset(&timeouts, 0, sizeof(timeouts));
    timeouts.ReadIntervalTimeout = 10;
    timeouts.ReadTotalTimeoutMultiplier = 0;
    timeouts.ReadTotalTimeoutConstant = 20;
    timeouts.WriteTotalTimeoutMultiplier = 0;
    timeouts.WriteTotalTimeoutConstant = 1000;
    SetCommTimeouts(sp->hCom, &timeouts);

    PurgeComm(sp->hCom, PURGE_RXCLEAR | PURGE_TXCLEAR);
    return 1;
}

static void slip_close(SlipPort *sp) {
    if (sp->hCom && sp->hCom != INVALID_HANDLE_VALUE) {
        CloseHandle(sp->hCom);
        sp->hCom = INVALID_HANDLE_VALUE;
    }
}

static int slip_send_packet(SlipPort *sp, const uint8_t *pkt, size_t len) {
    uint8_t frame[MAX_SLIP_BUF];
    size_t pos = 0;

    if (len > MAX_IP_PKT) return 0;

    frame[pos++] = SLIP_END;
    for (size_t i = 0; i < len; i++) {
        if (pkt[i] == SLIP_END) {
            frame[pos++] = SLIP_ESC;
            frame[pos++] = SLIP_ESC_END;
        } else if (pkt[i] == SLIP_ESC) {
            frame[pos++] = SLIP_ESC;
            frame[pos++] = SLIP_ESC_ESC;
        } else {
            frame[pos++] = pkt[i];
        }
    }
    frame[pos++] = SLIP_END;

    DWORD written = 0;
    if (!WriteFile(sp->hCom, frame, (DWORD)pos, &written, NULL) || written != pos) {
        return 0;
    }
    FlushFileBuffers(sp->hCom);
    return 1;
}

static int slip_recv_packet(SlipPort *sp, uint8_t *out_pkt, size_t max_len, size_t *out_len) {
    ULONGLONG deadline = GetTickCount64() + sp->timeout_ms;
    uint8_t chunk[512];

    while (GetTickCount64() < deadline) {
        DWORD bytes_read = 0;
        if (!ReadFile(sp->hCom, chunk, sizeof(chunk), &bytes_read, NULL)) {
            return 0;
        }
        if (bytes_read == 0) {
            continue;
        }

        for (DWORD i = 0; i < bytes_read; i++) {
            uint8_t b = chunk[i];
            if (b == SLIP_END) {
                sp->escaped = 0;
                if (sp->overflow) {
                    sp->overflow = 0;
                    sp->rx_len = 0;
                    continue;
                }
                if (sp->rx_len > 0) {
                    if (sp->rx_len <= max_len) {
                        memcpy(out_pkt, sp->rx_buf, sp->rx_len);
                        *out_len = sp->rx_len;
                        sp->rx_len = 0;
                        return 1;
                    }
                    sp->rx_len = 0;
                }
            } else if (sp->escaped) {
                sp->escaped = 0;
                uint8_t decoded = b;
                if (b == SLIP_ESC_END) decoded = SLIP_END;
                else if (b == SLIP_ESC_ESC) decoded = SLIP_ESC;

                if (sp->rx_len < sizeof(sp->rx_buf)) {
                    sp->rx_buf[sp->rx_len++] = decoded;
                } else {
                    sp->overflow = 1;
                }
            } else if (b == SLIP_ESC) {
                sp->escaped = 1;
            } else {
                if (sp->rx_len < sizeof(sp->rx_buf)) {
                    sp->rx_buf[sp->rx_len++] = b;
                } else {
                    sp->overflow = 1;
                }
            }
        }
    }
    return 0;
}

/* --- Raw IPv4 Layer --- */

static int raw_send_ip(RawNet *net, uint8_t proto, const uint8_t *payload, size_t payload_len) {
    uint8_t pkt[MAX_IP_PKT];
    uint16_t total_len = (uint16_t)(20 + payload_len);

    if (total_len > MAX_IP_PKT) return 0;

    memset(pkt, 0, 20);
    net->ip_id++;

    pkt[0] = 0x45; /* Version 4, IHL 5 */
    pkt[1] = 0x00;
    write_be16(pkt + 2, total_len);
    write_be16(pkt + 4, net->ip_id);
    write_be16(pkt + 6, 0x0000); /* Flags / Frag offset */
    pkt[8] = 64;   /* TTL */
    pkt[9] = proto;
    write_be16(pkt + 10, 0x0000);
    memcpy(pkt + 12, &net->src_ip, 4);
    memcpy(pkt + 16, &net->dst_ip, 4);

    uint16_t ip_csum = inet_checksum(pkt, 20);
    write_be16(pkt + 10, ip_csum);

    memcpy(pkt + 20, payload, payload_len);
    return slip_send_packet(net->slip, pkt, total_len);
}

static int raw_recv_ip(RawNet *net, uint8_t expected_proto,
                       uint32_t *out_src_ip, uint8_t *out_ttl,
                       uint8_t *out_payload, size_t max_payload, size_t *out_len) {
    ULONGLONG deadline = GetTickCount64() + net->slip->timeout_ms;
    uint8_t raw[MAX_IP_PKT];

    while (GetTickCount64() < deadline) {
        size_t raw_len = 0;
        if (!slip_recv_packet(net->slip, raw, sizeof(raw), &raw_len)) {
            continue;
        }
        if (raw_len < 20) continue;
        if ((raw[0] >> 4) != 4) continue;

        size_t ihl = (size_t)(raw[0] & 0x0F) * 4;
        if (ihl < 20 || raw_len < ihl) continue;

        uint16_t ip_total_len = read_be16(raw + 2);
        if (ip_total_len > raw_len || ip_total_len < ihl) continue;

        if (raw[9] != expected_proto) continue;
        if (memcmp(raw + 16, &net->src_ip, 4) != 0) continue; /* Not addressed to us */

        size_t payload_len = ip_total_len - ihl;
        if (payload_len > max_payload) continue;

        if (out_src_ip) memcpy(out_src_ip, raw + 12, 4);
        if (out_ttl) *out_ttl = raw[8];
        memcpy(out_payload, raw + ihl, payload_len);
        *out_len = payload_len;
        return 1;
    }
    return 0;
}

/* --- Raw UDP Layer --- */

static int raw_send_udp(RawNet *net, uint16_t src_port, uint16_t dst_port,
                        const uint8_t *payload, size_t payload_len) {
    uint8_t udp[MAX_IP_PKT];
    uint16_t udp_len = (uint16_t)(8 + payload_len);

    if (20 + udp_len > MAX_IP_PKT) return 0;

    write_be16(udp + 0, src_port);
    write_be16(udp + 2, dst_port);
    write_be16(udp + 4, udp_len);
    write_be16(udp + 6, 0x0000);
    memcpy(udp + 8, payload, payload_len);

    /* UDP Pseudo-header Checksum */
    uint8_t pseudo[12 + MAX_IP_PKT];
    memcpy(pseudo + 0, &net->src_ip, 4);
    memcpy(pseudo + 4, &net->dst_ip, 4);
    pseudo[8] = 0;
    pseudo[9] = IP_PROTO_UDP;
    write_be16(pseudo + 10, udp_len);
    memcpy(pseudo + 12, udp, udp_len);

    uint16_t udp_csum = inet_checksum(pseudo, 12 + udp_len);
    if (udp_csum == 0) udp_csum = 0xFFFF;
    write_be16(udp + 6, udp_csum);

    return raw_send_ip(net, IP_PROTO_UDP, udp, udp_len);
}

static int raw_recv_udp(RawNet *net, uint16_t expected_dst_port,
                        uint16_t *out_src_port, uint8_t *out_buf, size_t max_buf, size_t *out_len) {
    ULONGLONG deadline = GetTickCount64() + net->slip->timeout_ms;
    uint8_t ip_payload[MAX_IP_PKT];

    while (GetTickCount64() < deadline) {
        size_t ip_payload_len = 0;
        if (!raw_recv_ip(net, IP_PROTO_UDP, NULL, NULL, ip_payload, sizeof(ip_payload), &ip_payload_len)) {
            continue;
        }
        if (ip_payload_len < 8) continue;

        uint16_t src_port = read_be16(ip_payload + 0);
        uint16_t dst_port = read_be16(ip_payload + 2);
        uint16_t udp_len  = read_be16(ip_payload + 4);

        if (dst_port != expected_dst_port) continue;
        if (udp_len < 8 || udp_len > ip_payload_len) continue;

        size_t data_len = udp_len - 8;
        if (data_len > max_buf) continue;

        memcpy(out_buf, ip_payload + 8, data_len);
        *out_src_port = src_port;
        *out_len = data_len;
        return 1;
    }
    return 0;
}

/* --- ICMP Ping Client Layer (RFC 792) --- */

static int icmp_ping(RawNet *net, const char *dst_ip_str, int count, size_t payload_size) {
    if (payload_size > MAX_IP_PKT - 28) {
        payload_size = MAX_IP_PKT - 28;
    }

    uint16_t ping_id = (uint16_t)(GetCurrentProcessId() & 0xFFFF);
    uint8_t tx_icmp[MAX_IP_PKT];
    uint8_t rx_icmp[MAX_IP_PKT];

    int sent = 0;
    int received = 0;
    ULONGLONG rtt_min = ~0ULL;
    ULONGLONG rtt_max = 0;
    ULONGLONG rtt_sum = 0;

    printf("Pinging %s with %zu bytes of data:\n", dst_ip_str, payload_size);

    for (int seq = 1; seq <= count; seq++) {
        size_t icmp_len = 8 + payload_size;
        memset(tx_icmp, 0, 8);
        tx_icmp[0] = ICMP_ECHO_REQUEST;
        tx_icmp[1] = 0; /* Code 0 */
        write_be16(tx_icmp + 2, 0x0000); /* Checksum placeholder */
        write_be16(tx_icmp + 4, ping_id);
        write_be16(tx_icmp + 6, (uint16_t)seq);

        for (size_t i = 0; i < payload_size; i++) {
            tx_icmp[8 + i] = (uint8_t)('a' + (i % 23));
        }

        uint16_t csum = inet_checksum(tx_icmp, icmp_len);
        write_be16(tx_icmp + 2, csum);

        ULONGLONG t0 = GetTickCount64();
        if (!raw_send_ip(net, IP_PROTO_ICMP, tx_icmp, icmp_len)) {
            fprintf(stderr, "Serial write failed.\n");
            break;
        }
        sent++;

        int got_reply = 0;
        ULONGLONG deadline = t0 + net->slip->timeout_ms;

        while (GetTickCount64() < deadline) {
            uint32_t reply_src = 0;
            uint8_t reply_ttl = 0;
            size_t rx_len = 0;

            if (!raw_recv_ip(net, IP_PROTO_ICMP, &reply_src, &reply_ttl, rx_icmp, sizeof(rx_icmp), &rx_len)) {
                continue;
            }
            if (rx_len < 8) continue;

            uint8_t icmp_type = rx_icmp[0];
            uint8_t icmp_code = rx_icmp[1];
            uint16_t rx_id    = read_be16(rx_icmp + 4);
            uint16_t rx_seq   = read_be16(rx_icmp + 6);

            if (icmp_type == ICMP_ECHO_REPLY && icmp_code == 0 &&
                rx_id == ping_id && rx_seq == (uint16_t)seq) {
                ULONGLONG rtt = GetTickCount64() - t0;
                const uint8_t *ip_b = (const uint8_t *)&reply_src;

                received++;
                if (rtt < rtt_min) rtt_min = rtt;
                if (rtt > rtt_max) rtt_max = rtt;
                rtt_sum += rtt;

                if (rtt == 0) {
                    printf("Reply from %u.%u.%u.%u: bytes=%zu seq=%d time<1ms TTL=%u\n",
                           ip_b[0], ip_b[1], ip_b[2], ip_b[3], rx_len - 8, seq, reply_ttl);
                } else {
                    printf("Reply from %u.%u.%u.%u: bytes=%zu seq=%d time=%llums TTL=%u\n",
                           ip_b[0], ip_b[1], ip_b[2], ip_b[3], rx_len - 8, seq,
                           (unsigned long long)rtt, reply_ttl);
                }
                got_reply = 1;
                break;
            }
        }

        if (!got_reply) {
            printf("Request timed out (seq=%d).\n", seq);
        }

        if (seq < count) {
            Sleep(500);
        }
    }

    int lost = sent - received;
    int loss_pct = (sent > 0) ? ((lost * 100) / sent) : 100;
    printf("\nPing statistics for %s:\n"
           "    Packets: Sent = %d, Received = %d, Lost = %d (%d%% loss),\n",
           dst_ip_str, sent, received, lost, loss_pct);

    if (received > 0) {
        printf("Approximate round trip times in milli-seconds:\n"
               "    Minimum = %llums, Maximum = %llums, Average = %llums\n",
               (unsigned long long)rtt_min,
               (unsigned long long)rtt_max,
               (unsigned long long)(rtt_sum / (ULONGLONG)received));
    }

    return received > 0 ? 1 : 0;
}

/* --- TFTP Client Layer (RFC 1350) --- */

static void print_tftp_error(const uint8_t *pkt, size_t len) {
    if (len < 4) {
        fprintf(stderr, "\nTFTP Error: malformed error packet\n");
        return;
    }
    uint16_t code = read_be16(pkt + 2);
    char msg[512];
    size_t msg_len = len - 4;
    if (msg_len >= sizeof(msg)) msg_len = sizeof(msg) - 1;
    memcpy(msg, pkt + 4, msg_len);
    msg[msg_len] = '\0';
    fprintf(stderr, "\nTFTP Error %u: %s\n", code, msg);
}

static size_t build_rq(uint8_t *buf, size_t max_len, uint16_t opcode, const char *filename) {
    size_t fn_len = strlen(filename);
    size_t needed = 2 + fn_len + 1 + 5 + 1; /* opcode + filename\0 + "octet\0" */
    if (needed > max_len) return 0;

    write_be16(buf, opcode);
    memcpy(buf + 2, filename, fn_len + 1);
    memcpy(buf + 2 + fn_len + 1, "octet", 6);
    return needed;
}

static int tftp_get(RawNet *net, const char *remote_file, const char *local_file, int retries) {
    FILE *fp = fopen(local_file, "wb");
    if (!fp) {
        perror("Failed to open local file for writing");
        return 0;
    }

    uint16_t client_tid = (uint16_t)(49152 + (GetTickCount() % 16000));
    uint16_t server_tid = 0;
    int has_server_tid = 0;

    uint8_t tx_pkt[MAX_IP_PKT];
    uint8_t rx_pkt[MAX_IP_PKT];
    size_t rrq_len = build_rq(tx_pkt, sizeof(tx_pkt), OP_RRQ, remote_file);
    if (rrq_len == 0) {
        fprintf(stderr, "Remote filename too long.\n");
        fclose(fp);
        return 0;
    }

    uint16_t expected_block = 1;
    uint64_t total_bytes = 0;
    ULONGLONG t_start = GetTickCount64();

    while (1) {
        uint8_t ack_pkt[4];
        const uint8_t *send_ptr;
        size_t send_len;

        if (expected_block == 1 && !has_server_tid) {
            send_ptr = tx_pkt;
            send_len = rrq_len;
        } else {
            write_be16(ack_pkt, OP_ACK);
            write_be16(ack_pkt + 2, (uint16_t)(expected_block - 1));
            send_ptr = ack_pkt;
            send_len = 4;
        }

        uint16_t target_port = has_server_tid ? server_tid : TFTP_PORT;
        int got_block = 0;

        for (int attempt = 1; attempt <= retries; attempt++) {
            if (!raw_send_udp(net, client_tid, target_port, send_ptr, send_len)) {
                fprintf(stderr, "\nSerial write failed.\n");
                fclose(fp);
                return 0;
            }

            uint16_t src_port = 0;
            size_t rx_len = 0;
            if (!raw_recv_udp(net, client_tid, &src_port, rx_pkt, sizeof(rx_pkt), &rx_len)) {
                printf("\n[Timeout waiting for block %u, retry %d/%d]", expected_block, attempt, retries);
                continue;
            }

            if (rx_len < 4) continue;
            uint16_t opcode = read_be16(rx_pkt);

            if (opcode == OP_ERROR) {
                print_tftp_error(rx_pkt, rx_len);
                fclose(fp);
                return 0;
            }

            if (opcode == OP_DATA) {
                uint16_t block_num = read_be16(rx_pkt + 2);
                if (!has_server_tid) {
                    server_tid = src_port;
                    has_server_tid = 1;
                } else if (src_port != server_tid) {
                    continue;
                }

                if (block_num == expected_block) {
                    size_t data_len = rx_len - 4;
                    if (data_len > 0 && fwrite(rx_pkt + 4, 1, data_len, fp) != data_len) {
                        perror("\nFile write error");
                        fclose(fp);
                        return 0;
                    }
                    total_bytes += data_len;
                    printf("\rReceived block %u (%llu bytes)", block_num, (unsigned long long)total_bytes);
                    fflush(stdout);
                    got_block = 1;

                    if (data_len < BLOCK_SIZE) {
                        write_be16(ack_pkt, OP_ACK);
                        write_be16(ack_pkt + 2, block_num);
                        raw_send_udp(net, client_tid, server_tid, ack_pkt, 4);

                        double elapsed = (GetTickCount64() - t_start) / 1000.0;
                        if (elapsed < 0.001) elapsed = 0.001;
                        printf("\nDone! %llu bytes in %.2fs (%.0f B/s)\n",
                               (unsigned long long)total_bytes, elapsed, total_bytes / elapsed);
                        fclose(fp);
                        return 1;
                    }

                    expected_block++;
                    break;
                }
            }
        }

        if (!got_block) {
            fprintf(stderr, "\nTransfer aborted after %d retries on block %u.\n", retries, expected_block);
            fclose(fp);
            return 0;
        }
    }
}

static int tftp_put(RawNet *net, const char *local_file, const char *remote_file, int retries) {
    FILE *fp = fopen(local_file, "rb");
    if (!fp) {
        perror("Failed to open local file for reading");
        return 0;
    }

    uint16_t client_tid = (uint16_t)(49152 + (GetTickCount() % 16000));
    uint16_t server_tid = 0;

    uint8_t wrq_pkt[MAX_IP_PKT];
    uint8_t rx_pkt[MAX_IP_PKT];
    size_t wrq_len = build_rq(wrq_pkt, sizeof(wrq_pkt), OP_WRQ, remote_file);
    if (wrq_len == 0) {
        fprintf(stderr, "Remote filename too long.\n");
        fclose(fp);
        return 0;
    }

    /* 1. Send WRQ and wait for ACK 0 */
    int acked_zero = 0;
    for (int attempt = 1; attempt <= retries; attempt++) {
        if (!raw_send_udp(net, client_tid, TFTP_PORT, wrq_pkt, wrq_len)) {
            fprintf(stderr, "\nSerial write failed.\n");
            fclose(fp);
            return 0;
        }

        uint16_t src_port = 0;
        size_t rx_len = 0;
        if (!raw_recv_udp(net, client_tid, &src_port, rx_pkt, sizeof(rx_pkt), &rx_len)) {
            printf("\n[Timeout waiting for WRQ ACK 0, retry %d/%d]", attempt, retries);
            continue;
        }

        if (rx_len < 4) continue;
        uint16_t opcode = read_be16(rx_pkt);

        if (opcode == OP_ERROR) {
            print_tftp_error(rx_pkt, rx_len);
            fclose(fp);
            return 0;
        }
        if (opcode == OP_ACK && read_be16(rx_pkt + 2) == 0) {
            server_tid = src_port;
            acked_zero = 1;
            break;
        }
    }

    if (!acked_zero) {
        fprintf(stderr, "\nServer did not acknowledge WRQ.\n");
        fclose(fp);
        return 0;
    }

    /* 2. Stream 512-byte DATA blocks */
    uint16_t block_num = 1;
    uint64_t total_bytes = 0;
    ULONGLONG t_start = GetTickCount64();
    uint8_t data_pkt[4 + BLOCK_SIZE];

    while (1) {
        size_t chunk_len = fread(data_pkt + 4, 1, BLOCK_SIZE, fp);
        if (ferror(fp)) {
            perror("\nFile read error");
            fclose(fp);
            return 0;
        }

        write_be16(data_pkt, OP_DATA);
        write_be16(data_pkt + 2, block_num);

        int acked = 0;
        for (int attempt = 1; attempt <= retries; attempt++) {
            if (!raw_send_udp(net, client_tid, server_tid, data_pkt, 4 + chunk_len)) {
                fprintf(stderr, "\nSerial write failed.\n");
                fclose(fp);
                return 0;
            }

            uint16_t src_port = 0;
            size_t rx_len = 0;
            if (!raw_recv_udp(net, client_tid, &src_port, rx_pkt, sizeof(rx_pkt), &rx_len)) {
                printf("\n[Timeout waiting for ACK %u, retry %d/%d]", block_num, attempt, retries);
                continue;
            }

            if (src_port != server_tid || rx_len < 4) continue;
            uint16_t opcode = read_be16(rx_pkt);

            if (opcode == OP_ERROR) {
                print_tftp_error(rx_pkt, rx_len);
                fclose(fp);
                return 0;
            }
            if (opcode == OP_ACK && read_be16(rx_pkt + 2) == block_num) {
                total_bytes += chunk_len;
                printf("\rSent block %u (%llu bytes)", block_num, (unsigned long long)total_bytes);
                fflush(stdout);
                acked = 1;
                break;
            }
        }

        if (!acked) {
            fprintf(stderr, "\nTransfer aborted after %d retries on block %u.\n", retries, block_num);
            fclose(fp);
            return 0;
        }

        if (chunk_len < BLOCK_SIZE) {
            double elapsed = (GetTickCount64() - t_start) / 1000.0;
            if (elapsed < 0.001) elapsed = 0.001;
            printf("\nDone! %llu bytes in %.2fs (%.0f B/s)\n",
                   (unsigned long long)total_bytes, elapsed, total_bytes / elapsed);
            fclose(fp);
            return 1;
        }

        block_num++;
    }
}

/* --- CLI Entry Point --- */

static void print_usage(const char *prog) {
    printf("Usage:\n"
           "  %s [options] get <remote_file> [local_file]\n"
           "  %s [options] put <local_file> [remote_file]\n"
           "  %s [options] ping [count]\n\n"
           "Options:\n"
           "  --port <COMx>      Windows COM port (required, e.g. COM3)\n"
           "  --baud <rate>      Baud rate (default: 9600)\n"
           "  --src-ip <ip>      Client SLIP IPv4 address (default: 192.168.7.2)\n"
           "  --dst-ip <ip>      Server SLIP IPv4 address (default: 192.168.7.1)\n"
           "  --timeout <ms>     Packet timeout in milliseconds (default: 2000)\n"
           "  --retries <num>    Max retries per TFTP block (default: 5)\n"
           "  --count <num>      Number of ICMP echo requests for ping (default: 4)\n"
           "  --size <bytes>     ICMP payload size in bytes for ping (default: 32)\n",
           prog, prog, prog);
}

static const char *basename_ptr(const char *path) {
    const char *s1 = strrchr(path, '/');
    const char *s2 = strrchr(path, '\\');
    const char *best = (s1 > s2) ? s1 : s2;
    return best ? (best + 1) : path;
}

int main(int argc, char **argv) {
    const char *port = NULL;
    DWORD baud = 9600;
    const char *src_ip_str = "192.168.7.2";
    const char *dst_ip_str = "192.168.7.1";
    DWORD timeout_ms = 2000;
    int retries = 5;
    int ping_count = 4;
    int ping_count_set = 0;
    size_t ping_size = 32;

    const char *pos_args[3] = {NULL, NULL, NULL};
    int pos_count = 0;

    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--port") == 0 && i + 1 < argc) {
            port = argv[++i];
        } else if (strcmp(argv[i], "--baud") == 0 && i + 1 < argc) {
            baud = (DWORD)strtoul(argv[++i], NULL, 10);
        } else if (strcmp(argv[i], "--src-ip") == 0 && i + 1 < argc) {
            src_ip_str = argv[++i];
        } else if (strcmp(argv[i], "--dst-ip") == 0 && i + 1 < argc) {
            dst_ip_str = argv[++i];
        } else if (strcmp(argv[i], "--timeout") == 0 && i + 1 < argc) {
            timeout_ms = (DWORD)strtoul(argv[++i], NULL, 10);
        } else if (strcmp(argv[i], "--retries") == 0 && i + 1 < argc) {
            retries = atoi(argv[++i]);
        } else if (strcmp(argv[i], "--count") == 0 && i + 1 < argc) {
            ping_count = atoi(argv[++i]);
            ping_count_set = 1;
        } else if (strcmp(argv[i], "--size") == 0 && i + 1 < argc) {
            ping_size = (size_t)strtoul(argv[++i], NULL, 10);
        } else if (strcmp(argv[i], "-h") == 0 || strcmp(argv[i], "--help") == 0) {
            print_usage(argv[0]);
            return 0;
        } else if (argv[i][0] == '-') {
            fprintf(stderr, "Unknown option: %s\n", argv[i]);
            print_usage(argv[0]);
            return 1;
        } else if (pos_count < 3) {
            pos_args[pos_count++] = argv[i];
        } else {
            print_usage(argv[0]);
            return 1;
        }
    }

    if (!port || pos_count < 1) {
        print_usage(argv[0]);
        return 1;
    }

    const char *action = pos_args[0];

    uint32_t src_ip = 0, dst_ip = 0;
    if (!parse_ipv4(src_ip_str, &src_ip) || !parse_ipv4(dst_ip_str, &dst_ip)) {
        fprintf(stderr, "Invalid IPv4 address.\n");
        return 1;
    }

    SlipPort slip;
    if (!slip_open(&slip, port, baud, timeout_ms)) {
        return 1;
    }

    RawNet net;
    net.slip = &slip;
    net.src_ip = src_ip;
    net.dst_ip = dst_ip;
    net.ip_id = (uint16_t)(GetTickCount() & 0xFFFF);

    int ok = 0;
    if (strcmp(action, "ping") == 0) {
        if (!ping_count_set && pos_count >= 2) {
            ping_count = atoi(pos_args[1]);
        }
        if (ping_count <= 0) ping_count = 4;
        printf("PING %s (from %s) over %s @ %lu baud\n", dst_ip_str, src_ip_str, port, baud);
        ok = icmp_ping(&net, dst_ip_str, ping_count, ping_size);
    } else if (strcmp(action, "get") == 0) {
        if (pos_count < 2) {
            print_usage(argv[0]);
            slip_close(&slip);
            return 1;
        }
        const char *remote_file = pos_args[1];
        const char *local_file = (pos_count == 3) ? pos_args[2] : basename_ptr(remote_file);
        printf("GET %s -> %s over %s @ %lu baud\n", remote_file, local_file, port, baud);
        ok = tftp_get(&net, remote_file, local_file, retries);
    } else if (strcmp(action, "put") == 0) {
        if (pos_count < 2) {
            print_usage(argv[0]);
            slip_close(&slip);
            return 1;
        }
        const char *local_file = pos_args[1];
        const char *remote_file = (pos_count == 3) ? pos_args[2] : basename_ptr(local_file);
        printf("PUT %s -> %s over %s @ %lu baud\n", local_file, remote_file, port, baud);
        ok = tftp_put(&net, local_file, remote_file, retries);
    } else {
        fprintf(stderr, "Action must be 'get', 'put', or 'ping'.\n");
    }

    slip_close(&slip);
    return ok ? 0 : 1;
}
