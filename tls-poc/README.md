# tls-poc

These are the scripts and configs that end up on the VMs. Normally the Makefile in the main folder copies and runs them for you. This file is for installing it by hand on your own machines, plus a few notes.

What is here:

- setup_server.sh - web-server: builds Nginx and OpenSSL, makes the certificates, systemd service, test page
- setup_client.sh - test-client: tools, /etc/hosts, imports the Root CA, builds curl with HTTP/3
- conf/nginx_legacy.conf - the vulnerable profile
- conf/nginx_hardened.conf - TLS 1.3 only + HTTP/3
- scripts/switch_profile.sh - switches between legacy, hardened, hardened-aes and hardened-chacha
- www/ - the demo website

On the VMs everything goes to /opt/tls-poc.

## Installing by hand

You need two Debian 12 VMs on the 192.168.56.0/24 network with static IPs .10 (server) and .20 (client).

```
# on the server
scp -r tls-poc user@192.168.56.10:~
cd tls-poc && sudo ./setup_server.sh            # 10-15 min

# on the client
scp -r tls-poc user@192.168.56.20:~
scp user@192.168.56.10:/opt/tls-poc/pki/rootCA.crt /tmp/rootCA.crt
cd tls-poc && sudo ROOT_CA_SRC=/tmp/rootCA.crt ./setup_client.sh   # BUILD_CURL_H3=0 skips building curl
```

## Notes

In Nginx HTTP/3 is enabled with "listen 443 quic reuseport" and reuseport can only be in one server block.

ssl_ciphers does not affect TLS 1.3. The TLS 1.3 suites (AES-GCM or ChaCha20) are set with ssl_conf_command Ciphersuites, which switch_profile.sh writes to conf/snippets/tls_variant.conf.

OpenSSL is compiled into Nginx, you can check it with nginx-poc -V. The build uses enable-weak-ssl-ciphers so the legacy profile can offer weak ciphers.

The versions of Nginx, OpenSSL and curl are variables at the top of the setup scripts.

The server certificate is RSA-2048 on purpose, because only with RSA can the legacy profile do RSA key exchange without PFS.

0-RTT is off (ssl_early_data off). If you need it, switch_profile.sh can turn it on with EARLY_DATA=on, for example sudo EARLY_DATA=on /opt/tls-poc/scripts/switch_profile.sh hardened.

X25519MLKEM768 (post-quantum hybrid) is the first group in ssl_ecdh_curve. Clients that don't support it fall back to X25519.

The server also has /1KB.bin and /1MB.bin with random data, handy for timing and load tests.
