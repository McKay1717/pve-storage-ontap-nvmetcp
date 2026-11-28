PACKAGE = pve-storage-ontap-nvmetcp
VERSION = 1.4
PKGREL = 8
ARCH = all

DESTDIR =
PREFIX = /usr
PERLDIR = $(PREFIX)/share/perl5

DEB = $(PACKAGE)_$(VERSION)-$(PKGREL)_$(ARCH).deb

PERL_SOURCES = \
	PVE/Storage/Custom/OntapNvmeTcpPlugin.pm \
	PVE/Storage/OntapNvmeTcp/Api.pm

all: deb

.PHONY: tidy
tidy:
	echo $(PERL_SOURCES) | xargs proxmox-perltidy

# Tests the plugin in this tree; t/ is not installed. Off a PVE node, the
# tests that need PVE's own modules are skipped unless PERL5LIB has them,
# and prove still reports a pass: say so before the run.
.PHONY: test
test:
	@perl -e 'require PVE::Storage' 2>/dev/null || \
	    echo "NOTE: PVE::Storage cannot be loaded here: the plugin tests" \
	        "will be skipped and only the API tests run (see CONTRIBUTING.md)"
	prove -r t/

.PHONY: install
install:
	install -d $(DESTDIR)$(PERLDIR)/PVE/Storage/Custom
	install -d $(DESTDIR)$(PERLDIR)/PVE/Storage/OntapNvmeTcp
	install -m 0644 PVE/Storage/Custom/OntapNvmeTcpPlugin.pm \
		$(DESTDIR)$(PERLDIR)/PVE/Storage/Custom/OntapNvmeTcpPlugin.pm
	install -m 0644 PVE/Storage/OntapNvmeTcp/Api.pm \
		$(DESTDIR)$(PERLDIR)/PVE/Storage/OntapNvmeTcp/Api.pm
	install -d $(DESTDIR)$(PREFIX)/sbin
	install -m 0755 bin/ontapnvme-move $(DESTDIR)$(PREFIX)/sbin/ontapnvme-move
	install -m 0755 bin/ontapnvme-tls-key $(DESTDIR)$(PREFIX)/sbin/ontapnvme-tls-key

# The package's files are root:root whoever builds it: without
# --root-owner-group, dpkg-deb records the builder's user, and dpkg gives
# it the modules the PVE daemons load as root.
.PHONY: deb $(DEB)
deb $(DEB):
	rm -rf debian_build
	mkdir -p debian_build
	$(MAKE) DESTDIR=$(CURDIR)/debian_build install
	install -d -m 0755 debian_build/DEBIAN
	sed -e 's/@@VERSION@@/$(VERSION)/' \
	    -e 's/@@PKGRELEASE@@/$(PKGREL)/' \
	    -e 's/@@ARCH@@/$(ARCH)/' \
	    < debian/control.in > debian_build/DEBIAN/control
	install -m 0644 debian/triggers debian_build/DEBIAN/triggers
	install -m 0755 debian/postinst debian_build/DEBIAN/postinst
	install -d -m 0755 debian_build/$(PREFIX)/share/doc/$(PACKAGE)
	install -m 0644 debian/copyright \
		debian_build/$(PREFIX)/share/doc/$(PACKAGE)/
	install -m 0644 debian/changelog \
		debian_build/$(PREFIX)/share/doc/$(PACKAGE)/changelog.Debian
	gzip -9 debian_build/$(PREFIX)/share/doc/$(PACKAGE)/changelog.Debian
	dpkg-deb --root-owner-group --build debian_build
	mv debian_build.deb $(DEB)
	rm -rf debian_build

.PHONY: clean
clean:
	rm -rf debian_build *.deb
