# Makefile - "Securing a Webserver": lab environment with 2 VMs (web-server + test-client) in QEMU/KVM
#
#   make all       # start the VMs and install the lab
#   make vms       # start the VMs again after "make down" (no reinstall)
#   make ssh-web / ssh-client / status / down / clean
#

VM      := ./vms/vmctl.sh
VM_USER ?= $(shell id -un)
export VM_USER

.PHONY: help all vms setup setup-web setup-client ssh-web ssh-client status down clean

help:
	@sed -n '3,5p' Makefile

all: vms setup

# downloads the Debian image (first time only), creates the disks and starts both VMs
vms:
	$(VM) up
	$(VM) wait web
	$(VM) wait client

setup: setup-web setup-client

# web-server: build Nginx + OpenSSL, PKI, systemd, legacy profile
setup-web:
	$(VM) scp web $(CURDIR)/tls-poc /home/$(VM_USER)/
	$(VM) ssh web 'cd tls-poc && sudo ./setup_server.sh'

# test-client: tools, Root CA from the server, curl with HTTP/3
setup-client:
	$(VM) ssh web cat /opt/tls-poc/pki/rootCA.crt > vms/rootCA.crt
	$(VM) scp client $(CURDIR)/tls-poc $(CURDIR)/vms/rootCA.crt /home/$(VM_USER)/
	$(VM) ssh client 'cd tls-poc && sudo ROOT_CA_SRC=$$HOME/rootCA.crt ./setup_client.sh'

ssh-web:
	$(VM) ssh web

ssh-client:
	$(VM) ssh client

status:
	$(VM) status

down:
	$(VM) down

# deletes the VM disks (the Debian base image and the key stay)
clean: down
	$(VM) reset web
	$(VM) reset client
	rm -f vms/*.pid vms/*.log vms/rootCA.crt
