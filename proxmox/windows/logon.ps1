# Anmeldung eines Domänenkontos als Test (LogonUser, Typ interaktiv, als
# SYSTEM über den Gastagenten). Eingabe auf stdin, je eine Zeile:
# NetBIOS-Domäne, Konto, Passwort, Erwartung (ok oder denied), Realm.
# ok: Anmeldung gelingt; in der Sitzung (Impersonation) SYSVOL von dc.<realm>
#     lesen, danach hat die Anmeldesitzung ein Kerberos-TGT mit AES-256 und
#     kein RC4-Ticket (klist -li <Sitzung>). LogonUser allein legt keine
#     Tickets in den Cache.
# denied: Anmeldung scheitert mit 1385 (Anmeldetyp nicht gewährt), z. B.
#     durch „Lokal anmelden verweigern“.
$d = [Console]::In.ReadLine(); $u = [Console]::In.ReadLine(); $p = [Console]::In.ReadLine(); $want = [Console]::In.ReadLine(); $realm = [Console]::In.ReadLine()
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class HavoraLogon {
    [DllImport("advapi32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    public static extern bool LogonUser(string user, string domain, string password, int type, int provider, out IntPtr token);
    [DllImport("advapi32.dll", SetLastError = true)]
    public static extern bool GetTokenInformation(IntPtr token, int cls, IntPtr info, int len, out int ret);
    [DllImport("kernel32.dll")]
    public static extern bool CloseHandle(IntPtr handle);
    // TOKEN_STATISTICS (Klasse 10): AuthenticationId ab Byte 8
    public static string Session(IntPtr token) {
        IntPtr buf = Marshal.AllocHGlobal(64);
        int ret;
        try {
            if (!GetTokenInformation(token, 10, buf, 64, out ret)) return null;
            uint low = (uint)Marshal.ReadInt32(buf, 8);
            int high = Marshal.ReadInt32(buf, 12);
            return "0x" + (((long)high << 32) | low).ToString("x");
        } finally { Marshal.FreeHGlobal(buf); }
    }
}
'@
$t = [IntPtr]::Zero
$ok = [HavoraLogon]::LogonUser($u, $d, $p, 2, 0, [ref]$t)
$err = [Runtime.InteropServices.Marshal]::GetLastWin32Error()
if ($want -eq 'denied') {
    if ($ok) { [HavoraLogon]::CloseHandle($t) | Out-Null; "$u durfte sich lokal anmelden"; exit 1 }
    if ($err -ne 1385) { "${u}: Fehler $err statt 1385 (Anmeldetyp nicht gewährt)"; exit 1 }
    "OK $u lokal abgewiesen (1385, Anmeldetyp nicht gewährt)"
    exit 0
}
if (-not $ok) { "${u}: LogonUser scheitert mit Fehler $err"; exit 1 }
$session = [HavoraLogon]::Session($t)
$h = New-Object Microsoft.Win32.SafeHandles.SafeAccessTokenHandle($t)
$share = "\\dc.$realm\SYSVOL"
$seen = [System.Security.Principal.WindowsIdentity]::RunImpersonated($h, [Func[bool]]{ Test-Path $share })
"SYSVOL als ${u}: $seen"
$k = klist -li $session | Out-String
$h.Dispose()
$k
if ($k -notmatch 'krbtgt' -or $k -notmatch 'AES-256') { "kein Kerberos-TGT mit AES-256 in der Anmeldesitzung $session"; exit 1 }
if ($k -match 'RC4') { "RC4-Ticket in der Anmeldesitzung $session"; exit 1 }
"OK $u angemeldet (Sitzung $session), Kerberos-TGT mit AES-256, kein RC4"
