# Signing identity

GhostNotes is signed with a local self-signed certificate named "GhostNotes Dev", so macOS keeps
its microphone and system-audio permissions across rebuilds.

Create it once with macOS's built-in `/usr/bin/openssl` (LibreSSL). With Homebrew's OpenSSL 3, add
`-legacy` to the `pkcs12` command, or Keychain can't read the file.

    /usr/bin/openssl req -x509 -newkey rsa:2048 -sha256 -days 3650 -nodes -keyout key.pem -out cert.pem \
      -subj "/CN=GhostNotes Dev" -addext "basicConstraints=critical,CA:false" \
      -addext "keyUsage=critical,digitalSignature" -addext "extendedKeyUsage=critical,codeSigning"
    /usr/bin/openssl pkcs12 -export -inkey key.pem -in cert.pem -out id.p12 -passout pass:gn -name "GhostNotes Dev"
    security import id.p12 -k ~/Library/Keychains/login.keychain-db -P gn -T /usr/bin/codesign
    rm key.pem id.p12

Remove it:

    security delete-identity -c "GhostNotes Dev" ~/Library/Keychains/login.keychain-db

After removing it, `make install` fails unless `ALLOW_ADHOC=1` is set.
