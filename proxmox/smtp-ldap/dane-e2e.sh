#!/bin/bash
# E2E DANE (havora-proxy 0.3.0): Schlüssel des Wildcard-Zertifikats bleibt
# bei Erneuerungen gleich, Wechsel nur mit havora-proxy rotate-key. Als root
# auf dem Testserver, Pebble aus checks.sh (havora-proxy) als ACME-CA.
#
# Aufruf: dane-e2e.sh <schritt>, E2E_DOMAIN
#   stand          Schlüssel und Zertifikat merken, tlsa passt dazu
#   ohne-zertifikat  Zertifikat löschen, Caddy neu starten: neues Zertifikat, gleicher Schlüssel
#   erneuerung     Pebble mit 120 s Laufzeit, Erneuerung nach Ablauf von 2/3: gleicher Schlüssel
#   wechsel        rotate-key prepare, activate: neuer Schlüssel, alter TLSA-Wert genannt
set -u
domain=${E2E_DOMAIN:-e2e.example.org}
name=wildcard_.$domain
state=/root/dane-e2e.state
data=/srv/hv/proxy/data/caddy
dir=$(dirname "$(ls -t "$data"/certificates/*/"$name"/"$name".key | head -n 1)")
key=$dir/$name.key
crt=$dir/$name.crt

fail() { echo "FEHLER $*"; exit 1; }
spki_key() { openssl pkey -in "$1" -pubout -outform DER | sha256sum | cut -d' ' -f1; }
spki_crt() { openssl x509 -in "$1" -noout -pubkey | openssl pkey -pubin -outform DER | sha256sum | cut -d' ' -f1; }
serial() { openssl x509 -in "$crt" -noout -serial | cut -d= -f2; }
# Zertifikat, das Caddy für sso.<domain> ausliefert
served() {
	echo | openssl s_client -connect 127.0.0.1:10443 -servername "sso.$domain" 2>/dev/null |
		openssl x509 -noout -pubkey | openssl pkey -pubin -outform DER | sha256sum | cut -d' ' -f1
}
caddy() { systemctl --user -M hv-proxy@ "$@" havora-proxy-caddy.service; }
wait_crt() {
	for _ in $(seq 120); do
		[ -f "$crt" ] && [ "$(serial)" != "${1:-}" ] && return 0
		sleep 5
	done
	return 1
}
# Caddy liefert das neue Zertifikat aus (nach Neustart bzw. Erneuerung)
wait_served() {
	for _ in $(seq 60); do
		[ "$(served)" = "$1" ] && return 0
		sleep 2
	done
	return 1
}
# Pebble ist eine flüchtige Unit (testnetz) und nach einem Neustart weg;
# eine neue Instanz kennt das ACME-Konto von Caddy nicht
pebble_up() {
	timeout 3 bash -c '</dev/tcp/127.0.0.1/14000' 2>/dev/null && return 0
	systemd-run --unit e2e-pebble-neu -E PEBBLE_VA_NOSLEEP=1 -E PEBBLE_WFE_NONCEREJECT=0 \
		/usr/bin/pebble -config /etc/pebble/pebble.json -dnsserver 127.0.2.53:53 >/dev/null
	sleep 3
	rm -rf "$data"/acme/*/users
}
remember() { printf 'spki=%s\nserial=%s\n' "$(spki_key "$key")" "$(serial)" >"$state"; }

case $1 in
stand)
	remember
	. "$state"
	[ "$(spki_crt "$crt")" = "$spki" ] || fail "Zertifikat passt nicht zum Schlüssel"
	wait_served "$spki" || fail "ausgeliefertes Zertifikat hat einen anderen Schlüssel"
	havora-proxy tlsa | tee /dev/stderr | grep -q "^aktuell  3 1 1 $spki\$" || fail "havora-proxy tlsa nennt einen anderen Wert"
	grep -q reuse_private_keys /srv/hv/proxy/etc/Caddyfile || fail "reuse_private_keys fehlt im Caddyfile"
	echo "OK Schlüssel 3 1 1 $spki, Seriennummer $serial; tlsa und ausgeliefertes Zertifikat passen"
	;;
ohne-zertifikat)
	. "$state"
	pebble_up
	rm -f "$crt" "$dir/$name.json"
	caddy restart || fail "Caddy startet nicht"
	wait_crt "$serial" || fail "kein neues Zertifikat"
	[ "$(serial)" != "$serial" ] || fail "Seriennummer unverändert"
	[ "$(spki_key "$key")" = "$spki" ] || fail "neuer Schlüssel im Speicher"
	[ "$(spki_crt "$crt")" = "$spki" ] || fail "neues Zertifikat mit anderem Schlüssel"
	wait_served "$spki" || fail "ausgeliefertes Zertifikat hat einen anderen Schlüssel"
	echo "OK neues Zertifikat (Seriennummer $(serial)), Schlüssel unverändert 3 1 1 $spki"
	remember
	;;
erneuerung)
	. "$state"
	# Pebble mit kurzer Laufzeit neu starten (vergisst dabei die Konten)
	python3 - <<-'P'
		import json
		p = "/etc/pebble/pebble.json"
		c = json.load(open(p))
		c["pebble"]["certificateValidityPeriod"] = 120
		json.dump(c, open(p, "w"))
	P
	systemctl stop e2e-pebble.service e2e-pebble-neu.service e2e-pebble-kurz.service 2>/dev/null
	systemd-run --unit e2e-pebble-kurz -E PEBBLE_VA_NOSLEEP=1 -E PEBBLE_WFE_NONCEREJECT=0 \
		/usr/bin/pebble -config /etc/pebble/pebble.json -dnsserver 127.0.2.53:53 >/dev/null
	sleep 3
	rm -rf "$data"/acme/*/users "$crt" "$dir/$name.json"
	caddy restart || fail "Caddy startet nicht"
	wait_crt "$serial" || fail "kein Zertifikat von Pebble mit kurzer Laufzeit"
	start=$(date -d "$(openssl x509 -in "$crt" -noout -startdate | cut -d= -f2)" +%s)
	end=$(date -d "$(openssl x509 -in "$crt" -noout -enddate | cut -d= -f2)" +%s)
	[ $((end - start)) -le 300 ] || fail "Pebble stellt nicht kurz aus ($((end - start)) s, certificateValidityPeriod unbekannt?)"
	[ "$(spki_crt "$crt")" = "$spki" ] || fail "Zertifikat nach Wechsel der CA-Instanz mit anderem Schlüssel"
	short=$(serial)
	echo "OK Zertifikat mit $((end - start)) s Laufzeit, Schlüssel unverändert"
	# Nach 2/3 der Laufzeit ist eine Erneuerung fällig; Caddy prüft beim Start
	rest=$((end - $(date +%s) - 30))
	[ "$rest" -le 0 ] || sleep "$rest"
	caddy restart || fail "Caddy startet nicht"
	wait_crt "$short" || fail "keine Erneuerung"
	journalctl -q CONTAINER_NAME=havora-proxy-caddy --since -3min -o cat |
		grep -q '"msg":"renewing certificate"' || fail "Caddy hat nicht erneuert (Meldung renewing certificate fehlt)"
	[ "$(spki_key "$key")" = "$spki" ] || fail "Erneuerung mit neuem Schlüssel"
	[ "$(spki_crt "$crt")" = "$spki" ] || fail "erneuertes Zertifikat mit anderem Schlüssel"
	wait_served "$spki" || fail "ausgeliefertes Zertifikat hat einen anderen Schlüssel"
	echo "OK Erneuerung (renewing certificate, Seriennummer $(serial)), Schlüssel unverändert 3 1 1 $spki"
	remember
	;;
wechsel)
	. "$state"
	out=$(havora-proxy rotate-key prepare) || fail "prepare: $out"
	next=$(echo "$out" | sed -n 's/^ *3 1 1 \([0-9a-f]*\) *(nächster)$/\1/p')
	[ -n "$next" ] && [ "$next" != "$spki" ] || fail "prepare nennt keinen neuen Schlüssel: $out"
	[ "$(spki_key "$key")" = "$spki" ] || fail "prepare hat den aktiven Schlüssel geändert"
	echo "OK prepare: nächster Schlüssel 3 1 1 $next, aktiver unverändert"
	out=$(havora-proxy rotate-key activate) || fail "activate: $out"
	echo "$out" | grep -q "3 1 1 $spki jetzt entfernen" || fail "activate nennt den alten TLSA-Record nicht: $out"
	[ "$(spki_key "$key")" = "$next" ] && [ "$(spki_crt "$crt")" = "$next" ] || fail "Speicher nicht auf dem neuen Schlüssel"
	wait_served "$next" || fail "ausgeliefertes Zertifikat nicht mit dem neuen Schlüssel"
	ls /srv/hv/proxy/data/havora/previous-"$name"-*.key >/dev/null || fail "Sicherung des alten Schlüssels fehlt"
	echo "OK activate: Zertifikat mit dem neuen Schlüssel ausgeliefert, alter gesichert"
	remember
	;;
*) fail "unbekannter Schritt $1" ;;
esac
