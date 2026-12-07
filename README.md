# Securing a Webserver

Our project for Secure Communication Systems. The Makefile sets up a small lab with two Debian 12 VMs in QEMU/KVM:

- web-server (192.168.56.10, poc.local) - Nginx 1.30.6 with OpenSSL 3.5.9, built from source, with a legacy and a hardened profile
- test-client (192.168.56.20) - testssl.sh, sslscan, nmap, curl with HTTP/3, h2load, tshark, mitmproxy

The VMs talk to each other over a private network and go to the internet through QEMU NAT. You don't need root on the host.

## Requirements

Any Linux on x86_64 with KVM (WSL2 on Windows 11 works too), about 3 GB of free RAM and 10 GB of disk.

```
# Debian / Ubuntu
sudo apt install qemu-system-x86 qemu-utils genisoimage openssh-client curl make
# Fedora
sudo dnf install qemu-system-x86 qemu-img genisoimage openssh-clients curl make
# Arch
sudo pacman -S qemu-system-x86 qemu-img cdrtools openssh curl make

# access to KVM, then log out and in again
sudo usermod -aG kvm $USER
```

It also runs without KVM, but then it is really slow. Ports 2210, 2220, 8080, 8443 and 12345 on localhost have to be free.

## Setting up the lab

```
make all
```

This downloads the Debian image, starts both VMs and installs everything. The first time it takes about 20-30 minutes because Nginx, OpenSSL and curl are compiled. When it's done the server runs the legacy profile.

Other useful commands:

```
make ssh-web       # log in to the server
make ssh-client    # log in to the client
make status        # check if the VMs are running
make down          # shut them down
make vms           # start them again later (no reinstall)
make clean         # delete the VM disks
```

The user on the VMs has the same name as you on the host (you can change it with VM_USER=name). It has sudo without a password.

## Switching the server profile

```
make ssh-web
sudo /opt/tls-poc/scripts/switch_profile.sh hardened
```

The profiles are legacy, hardened, hardened-aes and hardened-chacha. The script checks the config with nginx -t before it reloads, and goes back to the old one if something is wrong.

## Experiment
On the server pick the profile (see above), then on the client run:

```
make ssh-client

testssl.sh --ip 192.168.56.10 poc.local:443
sslscan poc.local:443
nmap -p 443 --script ssl-enum-ciphers poc.local
sudo nmap -sU -p 443 poc.local

# try to force old protocol versions (SECLEVEL=0 so only the server decides)
openssl s_client -connect poc.local:443 -tls1   -cipher 'ALL:@SECLEVEL=0' </dev/null
openssl s_client -connect poc.local:443 -tls1_1 -cipher 'ALL:@SECLEVEL=0' </dev/null
openssl s_client -connect poc.local:443 -tls1_2 -cipher 'ALL:@SECLEVEL=0' </dev/null
openssl s_client -connect poc.local:443 -tls1_3 </dev/null

# try a single weak cipher (RSA key exchange, CBC)
openssl s_client -connect poc.local:443 -tls1_2 -cipher 'AES128-SHA:@SECLEVEL=0' </dev/null

# headers, port 80 and HTTP/3
curl -sI http://poc.local/
curl -sI https://poc.local/
curl-h3 -sI --http3-only https://poc.local/
```

testssl.sh needs --ip because it doesn't read /etc/hosts.

What you should see with legacy:

- TLS 1.0, 1.1, 1.2 and 1.3 are all enabled, and openssl connects with -tls1, -tls1_1 and -tls1_2, also with AES128-SHA
- testssl shows 3DES and old CBC ciphers as offered, SWEET32 as vulnerable, LUCKY13 as potentially vulnerable, and BEAST for TLS 1.0
- nmap grades the 3DES suites C and warns about SWEET32
- port 80 answers 200 OK without a redirect, there are no security headers and the Server header shows nginx/1.30.6
- UDP 443 is closed and curl-h3 fails, so there is no HTTP/3

What you should see with hardened:

- only TLS 1.3 is enabled, openssl with -tls1, -tls1_1, -tls1_2 and AES128-SHA fails with "alert protocol version" (alert number 70)
- nmap lists three TLS 1.3 suites (AES-256-GCM, ChaCha20-Poly1305, AES-128-GCM), all graded A
- testssl shows no 3DES or CBC, and SWEET32, LUCKY13 and BEAST are not vulnerable
- port 80 answers 301 to https://poc.local/
- HTTPS and HTTP/3 both return 200 with Strict-Transport-Security, Content-Security-Policy, X-Frame-Options and X-Content-Type-Options, and the Server header is just nginx
- UDP 443 shows open|filtered

Some things look like errors but aren't. If you try RC4-SHA or DES-CBC3-SHA you get "no cipher match" because the client's own openssl (3.0 from Debian) doesn't have them, so this comes from the client and not the server. testssl reports "QUIC: Local problem" and for hardened "ALPN/HTTP2 not offered", which are limits of testssl itself (curl shows HTTP/2 and HTTP/3 work). "Chain of trust NOT ok" and missing OCSP are because we use our own Root CA. testssl lists X25519MLKEM768 under KEMs offered for both profiles, because it's on by default in OpenSSL 3.5.

More notes and how to install everything by hand without the Makefile are in tls-poc/README.md.

This is only meant for a closed lab. The SSH key has no password, sudo has no password, and the legacy profile is vulnerable on purpose.
