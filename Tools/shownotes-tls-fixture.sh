#!/bin/zsh
# Generates the show-notes view tests' loopback TLS certificate (ShownotesSubresourceTests) unless this checkout has a
# valid one. The view-test scheme's pre-action runs it before every test run. The certificate and key are for 127.0.0.1,
# live only in the ignored .work folder and are never committed. Nothing is added to a trust store: a debug-only hook in
# the notes trusts exactly this certificate's fingerprint.
set -eu
cd "$(dirname "$0")/.."
OUT=${1:-.work/test-fixtures/shownotes-tls}
mkdir -p "$OUT"; chmod 700 "$OUT"
[ -f "$OUT/trusted.p12" ] && /usr/bin/openssl x509 -checkend 86400 -noout -in "$OUT/trusted.pem" > /dev/null && exit
for name in trusted; do
  cat > "$OUT/$name.cnf" <<'EOF'
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = 127.0.0.1
[ext]
subjectAltName = IP:127.0.0.1
basicConstraints = critical, CA:FALSE
keyUsage = critical, digitalSignature, keyEncipherment
extendedKeyUsage = serverAuth
EOF
  /usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 30 -config "$OUT/$name.cnf" \
    -keyout "$OUT/$name.key" -out "$OUT/$name.pem" 2>/dev/null
  # The PKCS #12 passphrase only satisfies the import API; the files never leave this machine.
  /usr/bin/openssl pkcs12 -export -inkey "$OUT/$name.key" -in "$OUT/$name.pem" -name "$name" \
    -certpbe PBE-SHA1-3DES -keypbe PBE-SHA1-3DES -passout pass:fixture -out "$OUT/$name.p12"
done
echo "Show-notes TLS fixture certificate in $OUT"
