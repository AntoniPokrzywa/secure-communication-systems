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