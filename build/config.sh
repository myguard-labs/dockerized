#!/bin/bash
# Docker base image configuration
# Central source of truth for all dockerized build parameters

# ============================================================================
# DISTRO VERSIONS
# ============================================================================

# Ubuntu LTS / Latest stable to use for base image FROM clause
export UBUNTULTS="resolute"

# Debian stable version to use for base image FROM clause
export DEBIANSTABLE="trixie"

# ============================================================================
# DOCKER BASE IMAGE TAG NAMING
# ============================================================================
# These tags are used when referencing already-built base images in FROM lines
# e.g., FROM eilandert/ubuntu-base:rolling

export UBUNTU_BASE_TAG="rolling"       # Tag for ubuntu-base image
export DEBIAN_BASE_TAG="stable"        # Tag for debian-base image

# ============================================================================
# DOCKER REGISTRY CONFIGURATION
# ============================================================================

export DOCKER_REGISTRY_DOMAIN="docker.io"
export DOCKER_REGISTRY_USER="eilandert"

# Full registry prefix for use in image references
export DOCKER_REGISTRY_PREFIX="${DOCKER_REGISTRY_DOMAIN}/${DOCKER_REGISTRY_USER}"

# ============================================================================
# IMAGE NAME PREFIXES
# ============================================================================

export IMAGE_PREFIX_UBUNTU_BASE="ubuntu-base"
export IMAGE_PREFIX_DEBIAN_BASE="debian-base"
export IMAGE_PREFIX_PHP_FPM="php-fpm"
export IMAGE_PREFIX_NGINX="nginx"
export IMAGE_PREFIX_ANGIE="angie"
export IMAGE_PREFIX_APACHE="apache-phpfpm"

# ============================================================================
# PHP VERSIONS TO BUILD
# ============================================================================
# Used by: php-fpm/.generate.sh, nginx/.generate.sh, apache-phpfpm/.generate.sh

declare -ga PHP_VERSIONS=(5.6 7.4 8.0 8.2 8.4 8.5 8.6)

# ============================================================================
# REPOSITORY INFORMATION
# ============================================================================

export GITHUB_REPO_URL="https://github.com/myguard-labs/dockerized"
export GITHUB_REPO_USER="eilandert"

# ============================================================================
# PHP VERSION REMOVAL MARKERS
# ============================================================================
# Used in php-fpm/.generate.sh. The template marks ext lines that disappear
# in a given PHP version with #removedinphpXY# (e.g. #removedinphp80#php-json).
#
# A line tagged "removedinphpXY" must be deleted from every Dockerfile whose
# PHP version is >= X.Y, because the package no longer exists upstream. The
# generator computes this list dynamically from PHP_VERSIONS now — this map
# is kept for documentation / override only.
#
# Threshold for each marker (cutoff version at/above which the line is dropped):
declare -gA PHP_REMOVAL_CUTOFF=(
    [removedinphp72]="7.2"
    [removedinphp74]="7.4"
    [removedinphp80]="8.0"
)

# ============================================================================
# PHP PACKAGES MISSING FROM ondrej-php Ubuntu mirror (resolute)
# ============================================================================
# These Ubuntu-only exclusions cover the legacy package sets. The mirror
# ships the full PHP 8.6 extension set on Resolute.

# Extensions excluded from the legacy Ubuntu package sets.
declare -ga PHP_UBUNTU_MISSING_EXTS=(
    igbinary
    imagick
    memcache
    memcached
    redis
    zstd
    snuffleupagus
)

# Extensions excluded from the legacy Ubuntu sets starting at this version.
declare -gA PHP_UBUNTU_MISSING_CUTOFF=(
    [imap]="8.4"
    [pspell]="8.4"
)

# ============================================================================
# PHP PACKAGES MISSING PER VERSION (both distros)
# ============================================================================
# Package exclusions for both distros. PHP 8.5 and 8.6 bundle OPcache.
declare -gA PHP_VERSION_MISSING_EXTS=(
    [5.6]="igbinary imagick memcache memcached redis zstd snuffleupagus"
    [8.5]="opcache"
    [8.6]="opcache"
)
