include $(TOPDIR)/rules.mk

PKG_NAME:=luci-app-client-monitor
PKG_VERSION:=1.0.0
PKG_RELEASE:=4
PKG_LICENSE:=MIT
PKG_MAINTAINER:=Mahid
PKG_URL:=https://github.com/OppsError404/luci-app-client-monitor

include $(INCLUDE_DIR)/package.mk

CM_MODULES:=/usr/share/ucode/luci/client_monitor
CM_TEMPLATE:=/usr/share/ucode/luci/template/client_monitor
CM_ASSETS:=/www/luci-static/resources/view/client_monitor
CM_PLUGIN:=/usr/share/rpcd/ucode
CM_ACL:=/usr/share/rpcd/acl.d
CM_MENU:=/usr/share/luci/menu.d
CM_META:=/usr/share/client-monitor

define Package/luci-app-client-monitor
  SECTION:=luci
  CATEGORY:=LuCI
  TITLE:=Client Monitor
  DEPENDS:=+luci-base +rpcd-mod-ucode +ucode +ucode-mod-fs +ucode-mod-ubus +ucode-mod-uci +uclient-fetch +ca-bundle
  PKGARCH:=all
endef

define Package/luci-app-client-monitor/description
  A real-time client usage monitoring UI for OpenWrt LuCI.
endef

define Build/Configure
endef

define Build/Compile
	find $(PKG_BUILD_DIR)$(CM_ASSETS) -type f ! -name '*.gz' -exec gzip -9n -kf {} +
endef

define Package/luci-app-client-monitor/install
	$(INSTALL_DIR) $(1)$(CM_MODULES) $(1)$(CM_TEMPLATE) $(1)$(CM_ASSETS) \
		$(1)$(CM_PLUGIN) $(1)$(CM_ACL) $(1)$(CM_MENU) $(1)$(CM_META) \
		$(1)/usr/libexec $(1)/usr/bin $(1)/usr/sbin $(1)/etc/init.d $(1)/etc/hotplug.d/net
	$(INSTALL_DATA) $(PKG_BUILD_DIR)$(CM_MODULES)/*.uc $(1)$(CM_MODULES)/
	$(INSTALL_DATA) $(PKG_BUILD_DIR)$(CM_TEMPLATE)/client_monitor.ut $(1)$(CM_TEMPLATE)/
	$(INSTALL_DATA) $(PKG_BUILD_DIR)$(CM_PLUGIN)/client_monitor.uc $(1)$(CM_PLUGIN)/
	$(INSTALL_DATA) $(PKG_BUILD_DIR)$(CM_ACL)/luci-app-client-monitor.json $(1)$(CM_ACL)/
	$(INSTALL_DATA) $(PKG_BUILD_DIR)$(CM_MENU)/luci-app-client-monitor.json $(1)$(CM_MENU)/
	$(INSTALL_DATA) $(PKG_BUILD_DIR)$(CM_ASSETS)/*.gz $(1)$(CM_ASSETS)/
	$(INSTALL_BIN) $(PKG_BUILD_DIR)/usr/libexec/client-monitor-*.uc $(1)/usr/libexec/
	$(INSTALL_BIN) $(PKG_BUILD_DIR)/usr/bin/ap_monitor $(1)/usr/bin/
	$(INSTALL_BIN) $(PKG_BUILD_DIR)/usr/sbin/client_monitor_collect $(1)/usr/sbin/
	$(INSTALL_BIN) $(PKG_BUILD_DIR)/etc/init.d/client_monitor $(1)/etc/init.d/
	$(INSTALL_BIN) $(PKG_BUILD_DIR)/etc/hotplug.d/net/99-client-monitor $(1)/etc/hotplug.d/net/
	printf '%s\n' '$(VERSION)' > $(1)$(CM_META)/version
endef

# APK owns file replacement and removes files dropped from the package.
define Package/luci-app-client-monitor/preinst
#!/bin/sh
[ -n "$${IPKG_INSTROOT}" ] && exit 0
[ "$${IPKG_NO_SCRIPT}" = '1' ] && exit 0
[ "$${PKG_UPGRADE}" = '1' ] || exit 0
[ -x /etc/init.d/client_monitor ] || exit 0
/etc/init.d/client_monitor stop >/dev/null || {
	printf '%s\n' 'Client Monitor: could not stop the old service' >&2
	exit 1
}
endef

define Package/luci-app-client-monitor/postinst
#!/bin/sh
[ -n "$${IPKG_INSTROOT}" ] && exit 0
action=prepare
/etc/init.d/client_monitor enabled && action=start
/usr/libexec/client-monitor-service.uc "$$action" >/dev/null || {
	printf '%s\n' 'Client Monitor: could not prepare assets or start the service' >&2
	exit 1
}
exec /etc/init.d/rpcd restart >/dev/null
endef

define Package/luci-app-client-monitor/prerm
#!/bin/sh
[ -n "$${IPKG_INSTROOT}" ] && exit 0
[ "$${PKG_UPGRADE}" = '1' ] && exit 0
/usr/libexec/client-monitor-service.uc remove >/dev/null || {
	printf '%s\n' 'Client Monitor: could not clean up runtime files' >&2
	exit 1
}
endef

define Package/luci-app-client-monitor/postrm
#!/bin/sh
[ -n "$${IPKG_INSTROOT}" ] && exit 0
[ "$${PKG_UPGRADE}" = '1' ] && exit 0
[ "$$1" = 'upgrade' ] && exit 0
exec /etc/init.d/rpcd restart >/dev/null
endef

$(eval $(call BuildPackage,luci-app-client-monitor))
