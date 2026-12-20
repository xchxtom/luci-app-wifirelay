# SPDX-License-Identifier: Apache-2.0
#
# LuCI Wi-Fi Relay (relayd pseudo bridge / WDS 4-address bridge)
# Pure scripts + static resources: nothing to compile, LUCI_PKGARCH=all.

include $(TOPDIR)/rules.mk

LUCI_TITLE:=LuCI Wi-Fi Relay (relayd / WDS)
LUCI_PKGARCH:=all
LUCI_DEPENDS:=+relayd +luci-proto-relay

PKG_NAME:=luci-app-wifirelay
PKG_VERSION:=2026.12.20
PKG_RELEASE:=2
PKG_LICENSE:=Apache-2.0

include $(TOPDIR)/feeds/luci/luci.mk

# call BuildPackage - OpenWrt buildroot signature
