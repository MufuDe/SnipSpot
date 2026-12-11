#!/bin/bash
# 生成一张本地自签名代码签名证书并导入登录钥匙串。
# 只做一次；之后 build.sh 会自动用它签名，TCC（屏幕录制权限）绑定到证书，重编译不用重新授权。
set -euo pipefail
cd "$(dirname "$0")"

NAME="SnipSpot Local Signing"
OPENSSL="$(command -v /opt/homebrew/bin/openssl || command -v openssl)"

if security find-certificate -c "$NAME" ~/Library/Keychains/login.keychain-db >/dev/null 2>&1; then
    echo "证书已存在：$NAME"
    exit 0
fi

mkdir -p signing && cd signing
cat > req.cnf <<'EOF'
[req]
distinguished_name = dn
x509_extensions = v3
prompt = no
[dn]
CN = SnipSpot Local Signing
O = Local
C = CN
[v3]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
subjectKeyIdentifier = hash
EOF

"$OPENSSL" req -x509 -newkey rsa:2048 -nodes -keyout key.pem -out cert.pem \
    -days 3650 -config req.cnf -extensions v3 >/dev/null 2>&1
"$OPENSSL" pkcs12 -export -inkey key.pem -in cert.pem -out id.p12 \
    -name "$NAME" -passout pass:SnipSpot -legacy >/dev/null 2>&1

security import id.p12 -k ~/Library/Keychains/login.keychain-db -P SnipSpot \
    -T /usr/bin/codesign -T /usr/bin/security >/dev/null

echo "已生成并导入证书：${NAME}（私钥留在 signing/key.pem，别外传）"