# MS-SNTP-Anfrage wie ein Windows-Domänenmitglied: 48 Byte NTP-Kopf,
# Schlüssel-ID (RID), 16 Byte leerer MAC. Signierte Antwort: 68 Byte.
import socket, struct, sys
rid = int(sys.argv[2]) if len(sys.argv) > 2 else 500
packet = bytes([int(sys.argv[3], 16) if len(sys.argv) > 3 else 0x1b]) + 47 * b"\0" + struct.pack("<I", rid) + 16 * b"\0"
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.settimeout(3)
s.sendto(packet, (sys.argv[1], 123))
try:
    data, _ = s.recvfrom(200)
    mac = data[52:68]
    print(f"Antwort {len(data)} Byte, Stratum {data[1]}, MAC {'gesetzt' if any(mac) else 'leer'}")
except socket.timeout:
    print("keine Antwort")
