#!/bin/bash
# Container image version
IMAGE_VERSION='v1.1.13'

# Component versions. The ENV defaults in server/openvpn.dockerfile and
# testing/openvpn_client_*.dockerfile must be kept in sync;
# scripts/check-updates.sh updates them all.
OPENVPN_VERSION='v2.7.10'
OPENVPN_EXPORTER_VERSION='v1.1.3'
GO_VERSION='1.27.5'
OPENSSL_VERSION='openssl-4.1.1'

# Test client images. They build OpenVPN and OpenSSL from source with the
# versions above (ENV defaults in testing/openvpn_client_*.dockerfile).
CLIENT_IMAGE_VERSIONS=("bookworm" "trixie" "resolute" "jammy")
