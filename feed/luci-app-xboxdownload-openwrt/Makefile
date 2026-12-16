include $(TOPDIR)/rules.mk

XBOXDOWNLOAD_SOURCE:=$(realpath $(CURDIR))/../..
XBOXDOWNLOAD_VERSION:=$(subst -r, ,$(strip $(shell cat "$(XBOXDOWNLOAD_SOURCE)/package/VERSION")))

PKG_NAME:=luci-app-xboxdownload-openwrt
PKG_VERSION:=$(word 1,$(XBOXDOWNLOAD_VERSION))
PKG_RELEASE:=$(word 2,$(XBOXDOWNLOAD_VERSION))
PKG_LICENSE:=AGPL-3.0-only
PKG_LICENSE_FILES:=LICENSE
PKG_FILE_DEPENDS:=$(XBOXDOWNLOAD_SOURCE)/package $(XBOXDOWNLOAD_SOURCE)/docs/assets/logo.svg $(XBOXDOWNLOAD_SOURCE)/LICENSE
PKG_CONFIG_DEPENDS:=CONFIG_USE_APK

include $(INCLUDE_DIR)/package.mk

define Package/$(PKG_NAME)
  SECTION:=luci
  CATEGORY:=LuCI
  SUBMENU:=3. Applications
  TITLE:=Xbox Download Helper
  URL:=https://github.com/Zachery-Liu/luci-app-xboxdownload-openwrt
  PKGARCH:=all
  DEPENDS:=+luci-base +dnsmasq +nftables +curl +ca-bundle +uclient-fetch +flock +!USE_APK:openssl-util
endef

define Package/$(PKG_NAME)/description
  Select Xbox download CDN nodes and configure HTTP redirects per device.
  Select uhttpd or nginx separately for redirects (uhttpd takes precedence).
  DNS-only operation needs neither HTTP server.
endef

define Build/Prepare
	$(INSTALL_DIR) $(PKG_BUILD_DIR)
	$(INSTALL_DATA) "$(XBOXDOWNLOAD_SOURCE)/LICENSE" "$(PKG_BUILD_DIR)/LICENSE"
endef

define Build/Compile
endef

define Package/$(PKG_NAME)/install
	sh "$(XBOXDOWNLOAD_SOURCE)/package/stage.sh" "$(1)" $(if $(CONFIG_USE_APK),apk,ipk)
endef

define Package/$(PKG_NAME)/conffiles
/etc/config/xboxdownload_openwrt
endef

define Package/$(PKG_NAME)/preinst
$(file <$(XBOXDOWNLOAD_SOURCE)/package/pre-upgrade)
endef

define Package/$(PKG_NAME)/postinst
$(file <$(XBOXDOWNLOAD_SOURCE)/package/post-install)
endef

define Package/$(PKG_NAME)/prerm
# OpenWrt's opkg wrapper passes the script path before the operation.
$(if $(CONFIG_USE_APK),,[ "$${2:-}" = remove ] || exit 0)
$(file <$(XBOXDOWNLOAD_SOURCE)/package/pre-deinstall)
endef

define Package/$(PKG_NAME)/postrm
#!/bin/sh
$(if $(CONFIG_USE_APK),,[ "$${1:-}" = remove ] || exit 0)
$(file <$(XBOXDOWNLOAD_SOURCE)/package/post-deinstall)
endef

define Package/$(PKG_NAME)-compat
  SECTION:=luci
  CATEGORY:=LuCI
  SUBMENU:=3. Applications
  TITLE:=Xbox Download Helper legacy Lua LuCI support
  PKGARCH:=all
  DEPENDS:=+$(PKG_NAME) +rpcd @!USE_APK
  LICENSE:=AGPL-3.0-only Apache-2.0 BSD-3-Clause MIT
endef

define Package/$(PKG_NAME)-compat/install
	sh "$(XBOXDOWNLOAD_SOURCE)/package/compat/stage.sh" "$(1)" "$(PKG_VERSION)-r$(PKG_RELEASE)"
endef

define Package/$(PKG_NAME)-compat/postinst
$(file <$(XBOXDOWNLOAD_SOURCE)/package/compat/refresh)
endef

define Package/$(PKG_NAME)-compat/postrm
$(file <$(XBOXDOWNLOAD_SOURCE)/package/compat/refresh)
endef

$(eval $(call BuildPackage,$(PKG_NAME)))
$(eval $(call BuildPackage,$(PKG_NAME)-compat))
