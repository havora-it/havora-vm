#!/bin/sh
# Auf dem Testserver als root: Paketquellen wie bei einem Kunden während der
# Übergangszeit (freehold-docs architektur/repos.md): havora-testing vom
# bashclub-Pulp (intern, direkt) und apt.bashclub.org testing für das
# Basis-OS, beide mit dem bashclub-Schlüssel.
#
# Aufruf: quelle.sh [<havora-uri>] [<bashclub-uri>]
#   APT_PROXY: HTTP-Proxy nur für den Rechner der Havora-Quelle (Testnetz:
#     apt-Cache der Infra-VM, z. B. http://10.91.0.20:3142)
set -eu
havora=${1:-http://192.168.221.6:8080/pulp/content/havora/testing}
bashclub=${2:-https://apt.bashclub.org/testing}
export DEBIAN_FRONTEND=noninteractive
apt-get -o DPkg::Lock::Timeout=300 install -qq -y ca-certificates curl >/dev/null
curl -fsSL -o /usr/share/keyrings/bashclub.asc https://apt.bashclub.org/gpg/bashclub.asc
if [ -n "${APT_PROXY:-}" ]; then
	h=${havora#*://}
	h=${h%%/*}
	h=${h%%:*}
	echo "Acquire::http::Proxy::$h \"$APT_PROXY\";" >/etc/apt/apt.conf.d/90havora-testing-proxy
fi
cat >/etc/apt/sources.list.d/havora-testing.sources <<S
Types: deb
URIs: $havora
Suites: trixie
Components: main
Signed-By: /usr/share/keyrings/bashclub.asc
S
# bashclub OS bringt seine Quelle schon mit (Kanal der ISO); nur ergänzen,
# wenn testing fehlt
if ! grep -rqs "${bashclub%/}" /etc/apt/sources.list.d/ /etc/apt/sources.list; then
	cat >/etc/apt/sources.list.d/bashclub-testing.sources <<S
Types: deb
URIs: $bashclub
Suites: trixie
Components: main
Signed-By: /usr/share/keyrings/bashclub.asc
S
fi
apt-get -o DPkg::Lock::Timeout=300 update -qq
apt-cache policy havora-core | sed -n '1,4p'
