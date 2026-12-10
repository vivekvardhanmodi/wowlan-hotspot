CC ?= gcc
CFLAGS ?= -O2 -Wall -Wextra -Werror
CPPFLAGS ?=
LDFLAGS ?=
PKG_CONFIG ?= pkg-config
STRIP ?= strip

PREFIX ?= /usr/local
SYSCONFDIR ?= /etc
SYSTEMD_SLEEP_DIR ?= /usr/lib/systemd/system-sleep
UDEV_RULES_DIR ?= /etc/udev/rules.d
MODPROBE_DIR ?= /etc/modprobe.d
NM_CONFD_DIR ?= /etc/NetworkManager/conf.d
DESTDIR ?=

INSTALL_NM ?= 1
INSTALL_RTW88 ?= 1
INSTALL_TOUCHPAD ?= 1
PURGE ?= 0

SRC := usr/src/wowlan-watch/wowlan-watch.c
BIN := usr/local/bin/wowlan-watch

.PHONY: all clean test install uninstall

all: $(BIN)

$(BIN): $(SRC)
	@$(PKG_CONFIG) --exists libnl-genl-3.0 || { \
		echo "Error: libnl-genl-3.0 development headers not found."; \
		echo "Install libnl (Arch: libnl, Debian/Ubuntu: libnl-genl-3-dev, Fedora: libnl3-devel)."; \
		exit 1; \
	}
	@mkdir -p $(dir $(BIN))
	$(CC) $(CPPFLAGS) $(CFLAGS) $$($(PKG_CONFIG) --cflags libnl-genl-3.0) $(SRC) -o $(BIN) $(LDFLAGS) $$($(PKG_CONFIG) --libs libnl-genl-3.0)
	@command -v $(STRIP) >/dev/null 2>&1 && $(STRIP) $(BIN) || true

test: all
	bash tests/test_wowlan.sh

install: all
	install -Dm755 $(BIN) $(DESTDIR)$(PREFIX)/bin/wowlan-watch
	install -Dm755 usr/local/lib/wowlan-hotspot/resume-handler $(DESTDIR)$(PREFIX)/lib/wowlan-hotspot/resume-handler
	install -Dm755 usr/lib/systemd/system-sleep/90-wowlan-hotspot $(DESTDIR)$(SYSTEMD_SLEEP_DIR)/90-wowlan-hotspot
	@if [ ! -e "$(DESTDIR)$(SYSCONFDIR)/wowlan-hotspot.conf" ]; then \
		install -Dm644 etc/wowlan-hotspot.conf.example "$(DESTDIR)$(SYSCONFDIR)/wowlan-hotspot.conf"; \
		echo "Installed default config to $(DESTDIR)$(SYSCONFDIR)/wowlan-hotspot.conf"; \
	else \
		echo "Preserving existing $(DESTDIR)$(SYSCONFDIR)/wowlan-hotspot.conf"; \
	fi
ifeq ($(INSTALL_NM),1)
	install -Dm644 etc/NetworkManager/conf.d/wake-on-wlan.conf $(DESTDIR)$(NM_CONFD_DIR)/wake-on-wlan.conf
endif
ifeq ($(INSTALL_RTW88),1)
	install -Dm644 etc/modprobe.d/rtw88-wow.conf $(DESTDIR)$(MODPROBE_DIR)/rtw88-wow.conf
endif
ifeq ($(INSTALL_TOUCHPAD),1)
	install -Dm644 etc/udev/rules.d/91-touchpad-sleep.rules $(DESTDIR)$(UDEV_RULES_DIR)/91-touchpad-sleep.rules
endif

uninstall:
	rm -f $(DESTDIR)$(PREFIX)/bin/wowlan-watch
	rm -f $(DESTDIR)$(PREFIX)/lib/wowlan-hotspot/resume-handler
	rmdir --ignore-fail-on-non-empty $(DESTDIR)$(PREFIX)/lib/wowlan-hotspot 2>/dev/null || true
	rm -f $(DESTDIR)$(SYSTEMD_SLEEP_DIR)/90-wowlan-hotspot
	rm -f $(DESTDIR)$(NM_CONFD_DIR)/wake-on-wlan.conf
	rm -f $(DESTDIR)$(MODPROBE_DIR)/rtw88-wow.conf
	rm -f $(DESTDIR)$(UDEV_RULES_DIR)/91-touchpad-sleep.rules
	rm -rf $(DESTDIR)/run/wowlan-hotspot
ifeq ($(PURGE),1)
	rm -f $(DESTDIR)$(SYSCONFDIR)/wowlan-hotspot.conf
endif

clean:
	rm -f $(BIN)
