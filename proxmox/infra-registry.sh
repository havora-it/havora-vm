#!/bin/sh
# Test-Registry auf der Infra-VM (Sandbox: spike-client), als root.
# registry:2 mit selbst signiertem Zertifikat für registry.freehold-office.de
# auf Port 443 (80 belegt Tang). Nur für Tests: Der Testserver bekommt den
# Namen per /etc/hosts und die Registry als "insecure" (sut-registry.conf).
# Wiederholbar. Aufruf: infra-registry.sh
set -eu
name=registry.freehold-office.de
dir=/srv/e2e-registry
DEBIAN_FRONTEND=noninteractive apt-get install -qq -y podman openssl >/dev/null
mkdir -p "$dir/data" "$dir/certs"
if [ ! -f "$dir/certs/registry.crt" ]; then
	openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 365 \
		-subj "/CN=$name" -addext "subjectAltName=DNS:$name" \
		-keyout "$dir/certs/registry.key" -out "$dir/certs/registry.crt" 2>/dev/null
fi
cat > /etc/containers/systemd/e2e-registry.container <<Q
# Test-Registry für freehold-vm (nur Sandbox)
[Container]
Image=docker.io/library/registry:2.8.3
ContainerName=e2e-registry
Volume=$dir/data:/var/lib/registry
Volume=$dir/certs:/certs:ro
Environment=REGISTRY_HTTP_ADDR=0.0.0.0:443
Environment=REGISTRY_HTTP_TLS_CERTIFICATE=/certs/registry.crt
Environment=REGISTRY_HTTP_TLS_KEY=/certs/registry.key
PublishPort=443:443

[Service]
Restart=always

[Install]
WantedBy=multi-user.target
Q
systemctl daemon-reload
systemctl restart e2e-registry.service
for _ in $(seq 30); do
	curl -sk "https://127.0.0.1/v2/" >/dev/null && break
	sleep 1
done
curl -sfk "https://127.0.0.1/v2/" >/dev/null
echo "Test-Registry läuft auf $(hostname -I | cut -d' ' -f1):443"
