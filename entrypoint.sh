#!/bin/sh
set -e

PACKAGE_DIR="/usr/share/nginx/html/packages"
GITHUB_REPO_LIST="painteau/apt-server"
REPOS_FILE="$PACKAGE_DIR/repos.txt"
OVERRIDE_FILE="$PACKAGE_DIR/override"
SYNC_INTERVAL=300  # Sync every 5 minutes (300 seconds)

ARCHITECTURES="amd64 arm64"
LOG_FILE="/var/log/apt-server.log"
DISTRO_CACHE_FILE="/tmp/apt-server-distros.cache"
DISTRO_CACHE_DURATION=86400  # 24 hours in seconds

# 📝 **Logging function**
log() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $1" | tee -a "$LOG_FILE"
}

log_error() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] ❌ ERROR: $1" | tee -a "$LOG_FILE" >&2
}

log_warning() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] ⚠️  WARNING: $1" | tee -a "$LOG_FILE"
}

# 🧹 **Cleanup function**
cleanup() {
    log "Cleaning up temporary files..."
    rm -f /root/gpg_key.asc "$REPOS_FILE"
}

trap cleanup EXIT INT TERM

# 🌐 **Fetch latest distribution versions from the web**
fetch_distributions() {
    log "🌐 Fetching latest distribution versions..."

    # Check cache validity
    if [ -f "$DISTRO_CACHE_FILE" ]; then
        CACHE_AGE=$(($(date +%s) - $(stat -c%Y "$DISTRO_CACHE_FILE" 2>/dev/null || stat -f%m "$DISTRO_CACHE_FILE" 2>/dev/null || echo 0)))
        if [ "$CACHE_AGE" -lt "$DISTRO_CACHE_DURATION" ]; then
            log "📦 Using cached distributions (age: ${CACHE_AGE}s)"
            . "$DISTRO_CACHE_FILE"
            return 0
        fi
    fi

    # Fallback distributions (used if fetching fails)
    FALLBACK_UBUNTU="jammy noble oracular plucky"
    FALLBACK_DEBIAN="bullseye bookworm trixie sid"

    UBUNTU_VERSIONS=""
    DEBIAN_VERSIONS=""

    # Try distro-info commands first (most reliable)
    if command -v distro-info >/dev/null 2>&1; then
        log "📋 Using distro-info to fetch versions..."

        # Fetch Ubuntu: supported + devel releases
        if UBUNTU_SUPPORTED=$(distro-info --supported 2>/dev/null | grep -E "^[a-z]+$"); then
            if UBUNTU_DEVEL=$(distro-info --devel 2>/dev/null | grep -E "^[a-z]+$"); then
                UBUNTU_VERSIONS="$UBUNTU_SUPPORTED $UBUNTU_DEVEL"
            else
                UBUNTU_VERSIONS="$UBUNTU_SUPPORTED"
            fi
            log "✅ Ubuntu versions fetched: $UBUNTU_VERSIONS"
        fi

        # Fetch Debian: stable + testing + unstable
        if DEBIAN_STABLE=$(distro-info --codename --stable -d 2>/dev/null | grep -E "^[a-z]+$"); then
            DEBIAN_TESTING=$(distro-info --codename --testing -d 2>/dev/null | grep -E "^[a-z]+$" || echo "")
            DEBIAN_VERSIONS="$DEBIAN_STABLE $DEBIAN_TESTING sid"
            log "✅ Debian versions fetched: $DEBIAN_VERSIONS"
        fi
    fi

    # Fallback: Try parsing from Ubuntu releases page
    if [ -z "$UBUNTU_VERSIONS" ]; then
        log "⚠️  distro-info failed for Ubuntu, trying web fetch..."

        # Fetch from Ubuntu releases API (launchpad)
        if command -v curl >/dev/null 2>&1; then
            UBUNTU_HTML=$(curl -s -m 10 "https://wiki.ubuntu.com/Releases" || echo "")
            if [ -n "$UBUNTU_HTML" ]; then
                # Extract supported codenames - look for common patterns
                UBUNTU_VERSIONS=$(echo "$UBUNTU_HTML" | grep -o '\b[a-z]\{5,\}' | sort -u | grep -E '^(focal|jammy|noble|oracular|plucky|mantic|lunar)' | tail -n 4 | tr '\n' ' ')
            fi
        fi

        if [ -z "$UBUNTU_VERSIONS" ]; then
            log_warning "Failed to fetch Ubuntu versions, using fallback"
            UBUNTU_VERSIONS="$FALLBACK_UBUNTU"
        else
            log "✅ Ubuntu versions fetched from web: $UBUNTU_VERSIONS"
        fi
    fi

    # Fallback: Try parsing from Debian releases page
    if [ -z "$DEBIAN_VERSIONS" ]; then
        log "⚠️  distro-info failed for Debian, trying web fetch..."

        if command -v curl >/dev/null 2>&1; then
            # Fetch Debian releases
            DEBIAN_HTML=$(curl -s -m 10 "https://www.debian.org/releases/" || echo "")
            if [ -n "$DEBIAN_HTML" ]; then
                # Try to extract stable and testing codenames
                DEBIAN_STABLE=$(echo "$DEBIAN_HTML" | grep -o 'codenamed.*<em>[a-z]*</em>' | sed -n 's/.*<em>\([a-z]*\)<\/em>.*/\1/p' | head -1)
                if [ -n "$DEBIAN_STABLE" ]; then
                    # Include stable, testing, and sid (always available)
                    DEBIAN_VERSIONS="$DEBIAN_STABLE trixie sid"
                fi
            fi
        fi

        if [ -z "$DEBIAN_VERSIONS" ]; then
            log_warning "Failed to fetch Debian versions, using fallback"
            DEBIAN_VERSIONS="$FALLBACK_DEBIAN"
        else
            log "✅ Debian versions fetched from web: $DEBIAN_VERSIONS"
        fi
    fi

    # Combine distributions
    DISTRIBUTIONS="$UBUNTU_VERSIONS $DEBIAN_VERSIONS"

    # Remove duplicates and clean up
    DISTRIBUTIONS=$(echo "$DISTRIBUTIONS" | tr ' ' '\n' | sort -u | tr '\n' ' ' | sed 's/ *$//')

    log "📋 Final distributions: $DISTRIBUTIONS"

    # Cache the results
    cat > "$DISTRO_CACHE_FILE" <<EOF
# Auto-generated distribution cache - $(date)
UBUNTU_VERSIONS="$UBUNTU_VERSIONS"
DEBIAN_VERSIONS="$DEBIAN_VERSIONS"
DISTRIBUTIONS="$DISTRIBUTIONS"
EOF

    log "💾 Distributions cached to $DISTRO_CACHE_FILE"

    return 0
}

# 🔑 **Check GPG Key**
if [ -z "$GPG_PRIVATE_KEY" ] || [ -z "$GPG_KEY_ID" ]; then
    log_error "GPG_PRIVATE_KEY or GPG_KEY_ID is missing! Exiting..."
    exit 1
fi

# 🔑 **Import GPG Key**
log "🔑 Importing GPG key..."

# Handle both formats: literal \n and actual newlines
GPG_KEY_FILE="/root/gpg_key.asc"
if echo "$GPG_PRIVATE_KEY" | grep -q '\\n'; then
    # Contains literal \n, need to convert
    echo "$GPG_PRIVATE_KEY" | sed 's/\\n/\n/g' > "$GPG_KEY_FILE"
else
    # Already has proper newlines
    printf "%s\n" "$GPG_PRIVATE_KEY" > "$GPG_KEY_FILE"
fi

if ! gpg --batch --import "$GPG_KEY_FILE" 2>&1 | tee -a "$LOG_FILE"; then
    log_error "GPG key import failed!"
    rm -f "$GPG_KEY_FILE"
    exit 1
fi
rm -f "$GPG_KEY_FILE"

if ! gpg --list-keys "$GPG_KEY_ID" >/dev/null 2>&1; then
    log_error "GPG key $GPG_KEY_ID not found after import!"
    exit 1
fi

log "✅ GPG key successfully imported."

# 🏗️ **Create repository structure**
create_repo_structure() {
    log "📁 Creating repository structure..."
    for DIST in $DISTRIBUTIONS; do
        for ARCH in $ARCHITECTURES; do
            if ! mkdir -p "$PACKAGE_DIR/dists/$DIST/main/binary-$ARCH"; then
                log_error "Failed to create directory for $DIST/$ARCH"
                return 1
            fi
        done
    done

    if ! mkdir -p "$PACKAGE_DIR/pool/main"; then
        log_error "Failed to create pool directory"
        return 1
    fi

    log "✅ Repository structure created successfully."
    return 0
}

# 🔄 **Fetch latest packages from GitHub**
fetch_packages() {
    log "📥 Fetching repos.txt from $GITHUB_REPO_LIST..."

    # Check if jq is available
    if ! command -v jq >/dev/null 2>&1; then
        log_warning "jq not found, falling back to grep/sed parsing"
        USE_JQ=false
    else
        USE_JQ=true
    fi

    # Fetch repos.txt with error handling
    RESPONSE=$(curl -s -w "\n%{http_code}" "https://api.github.com/repos/$GITHUB_REPO_LIST/contents/repos.txt")
    HTTP_CODE=$(echo "$RESPONSE" | tail -n1)
    BODY=$(echo "$RESPONSE" | sed '$d')

    if [ "$HTTP_CODE" != "200" ]; then
        log_error "GitHub API returned HTTP $HTTP_CODE for repos.txt"
        log_warning "Skipping sync, will retry in $SYNC_INTERVAL seconds..."
        return 1
    fi

    # Parse download URL using jq if available, fallback to grep
    if [ "$USE_JQ" = true ]; then
        LATEST_REPOS_URL=$(echo "$BODY" | jq -r '.download_url // empty')
    else
        LATEST_REPOS_URL=$(echo "$BODY" | grep -o '"download_url":"[^"]*"' | head -1 | cut -d'"' -f4)
    fi

    if [ -z "$LATEST_REPOS_URL" ]; then
        log_error "Failed to parse repos.txt download URL"
        return 1
    fi

    if ! wget -q -O "$REPOS_FILE" "$LATEST_REPOS_URL"; then
        log_error "Failed to download repos.txt from $LATEST_REPOS_URL"
        return 1
    fi
    log "✅ repos.txt downloaded."

    # Validate repos.txt exists and is readable
    if [ ! -f "$REPOS_FILE" ] || [ ! -r "$REPOS_FILE" ]; then
        log_error "repos.txt is not readable"
        return 1
    fi

    # Process each repository
    while IFS= read -r GITHUB_REPO || [ -n "$GITHUB_REPO" ]; do
        # Skip empty lines and comments
        case "$GITHUB_REPO" in
            ''|\#*) continue ;;
        esac

        log "🔄 Processing repo: '$GITHUB_REPO'..."

        # Fetch releases with error handling
        RELEASES_RESPONSE=$(curl -s -w "\n%{http_code}" "https://api.github.com/repos/$GITHUB_REPO/releases")
        RELEASES_HTTP_CODE=$(echo "$RELEASES_RESPONSE" | tail -n1)
        RELEASES_BODY=$(echo "$RELEASES_RESPONSE" | sed '$d')

        if [ "$RELEASES_HTTP_CODE" != "200" ]; then
            log_warning "GitHub API returned HTTP $RELEASES_HTTP_CODE for $GITHUB_REPO"
            continue
        fi

        # Parse .deb download URLs
        if [ "$USE_JQ" = true ]; then
            LATEST_DEB_URLS=$(echo "$RELEASES_BODY" | jq -r '.[].assets[]?.browser_download_url // empty | select(endswith(".deb"))')
        else
            LATEST_DEB_URLS=$(echo "$RELEASES_BODY" | grep -o '"browser_download_url":"[^"]*\.deb"' | cut -d'"' -f4)
        fi

        if [ -z "$LATEST_DEB_URLS" ]; then
            log_warning "No .deb files found for $GITHUB_REPO"
            continue
        fi

        # Download each .deb file
        echo "$LATEST_DEB_URLS" | while IFS= read -r URL; do
            [ -z "$URL" ] && continue

            FILE_NAME=$(basename "$URL")

            if [ -f "$PACKAGE_DIR/pool/main/$FILE_NAME" ]; then
                log "⚠️  File $FILE_NAME already exists, skipping download."
                continue
            fi

            log "⬇️  Downloading $URL..."
            if wget --no-verbose -P "$PACKAGE_DIR/pool/main" "$URL" 2>&1 | tee -a "$LOG_FILE"; then
                log "✅ Download complete: $FILE_NAME"
            else
                log_error "Failed to download $FILE_NAME"
            fi
        done
    done < "$REPOS_FILE"

    rm -f "$REPOS_FILE"
    return 0
}

# 📝 **Generate `override` file**
generate_override() {
    log "🔄 Regenerating override file..."

    # Clear override file
    : > "$OVERRIDE_FILE"

    # Check if any .deb files exist
    if ! find "$PACKAGE_DIR/pool/main" -maxdepth 1 -type f -name "*.deb" -print -quit | grep -q .; then
        log_warning "No .deb files found in pool"
        return 0
    fi

    find "$PACKAGE_DIR/pool/main" -maxdepth 1 -type f -name "*.deb" | while IFS= read -r DEB_FILE; do
        if ! PACKAGE_NAME=$(dpkg-deb --show --showformat='${Package}\n' "$DEB_FILE" 2>/dev/null); then
            log_warning "Failed to read package name from $DEB_FILE"
            continue
        fi

        SECTION="utils"
        PRIORITY="optional"

        echo "$PACKAGE_NAME $PRIORITY $SECTION" >> "$OVERRIDE_FILE"
        log "➕ Added override entry: $PACKAGE_NAME $PRIORITY $SECTION"
    done

    return 0
}

# 📦 **Generate repository metadata**
generate_metadata() {
    log "📝 Generating repository metadata..."

    for DIST in $DISTRIBUTIONS; do
        DIST_DIR="$PACKAGE_DIR/dists/$DIST"

        # Generate Packages files for each architecture
        for ARCH in $ARCHITECTURES; do
            BIN_DIR="$DIST_DIR/main/binary-$ARCH"

            if ! mkdir -p "$BIN_DIR"; then
                log_error "Failed to create directory $BIN_DIR"
                continue
            fi

            log "📦 Generating Packages for $DIST $ARCH..."

            # Check if any .deb files exist
            if ! find "$PACKAGE_DIR/pool/main" -maxdepth 1 -type f -name "*.deb" -print -quit | grep -q .; then
                log_warning "No .deb files found, creating empty package index"
                : > "$BIN_DIR/Packages"
                gzip -9c < "$BIN_DIR/Packages" > "$BIN_DIR/Packages.gz"
                continue
            fi

            # Generate Packages file once, then compress
            if ! dpkg-scanpackages --multiversion "$PACKAGE_DIR/pool/main" "$OVERRIDE_FILE" > "$BIN_DIR/Packages" 2>&1 | tee -a "$LOG_FILE"; then
                log_error "Failed to generate Packages file for $DIST $ARCH"
                continue
            fi

            # Compress the Packages file
            if ! gzip -9c < "$BIN_DIR/Packages" > "$BIN_DIR/Packages.gz"; then
                log_error "Failed to compress Packages file for $DIST $ARCH"
            fi
        done

        # Generate Release file once per distribution (not per architecture)
        log "📝 Generating Release file for $DIST..."
        RELEASE_FILE="$DIST_DIR/Release"

        cat <<EOF > "$RELEASE_FILE"
Origin: Gochu APT Server
Label: Gochu Repository
Suite: stable
Version: 1.0
Codename: $DIST
Architectures: $ARCHITECTURES
Components: main
Description: Custom APT repository for Ubuntu
Date: $(date -Ru)
EOF

        log "✅ Release file created."

        # 📌 **Generate hashes**
        log "🔢 Adding hash sums to Release file..."

        {
            echo "MD5Sum:"
            find "$DIST_DIR" -type f ! -name "Release" ! -name "InRelease" ! -name "Release.gpg" | while IFS= read -r FILE; do
                HASH=$(md5sum "$FILE" | awk '{print $1}')
                SIZE=$(stat -c%s "$FILE" 2>/dev/null || stat -f%z "$FILE" 2>/dev/null || echo "0")
                RELPATH=$(echo "$FILE" | sed "s|$DIST_DIR/||")
                printf " %s %s %s\n" "$HASH" "$SIZE" "$RELPATH"
            done

            echo "SHA1:"
            find "$DIST_DIR" -type f ! -name "Release" ! -name "InRelease" ! -name "Release.gpg" | while IFS= read -r FILE; do
                HASH=$(sha1sum "$FILE" | awk '{print $1}')
                SIZE=$(stat -c%s "$FILE" 2>/dev/null || stat -f%z "$FILE" 2>/dev/null || echo "0")
                RELPATH=$(echo "$FILE" | sed "s|$DIST_DIR/||")
                printf " %s %s %s\n" "$HASH" "$SIZE" "$RELPATH"
            done

            echo "SHA256:"
            find "$DIST_DIR" -type f ! -name "Release" ! -name "InRelease" ! -name "Release.gpg" | while IFS= read -r FILE; do
                HASH=$(sha256sum "$FILE" | awk '{print $1}')
                SIZE=$(stat -c%s "$FILE" 2>/dev/null || stat -f%z "$FILE" 2>/dev/null || echo "0")
                RELPATH=$(echo "$FILE" | sed "s|$DIST_DIR/||")
                printf " %s %s %s\n" "$HASH" "$SIZE" "$RELPATH"
            done
        } >> "$RELEASE_FILE"

        log "✅ Hashes added to Release file."

        # 🔏 **Sign the Release file**
        log "🔏 Signing Release file for $DIST..."

        if ! gpg --batch --yes --local-user "$GPG_KEY_ID" --clearsign -o "$DIST_DIR/InRelease" "$RELEASE_FILE" 2>&1 | tee -a "$LOG_FILE"; then
            log_error "Failed to create InRelease file for $DIST"
        else
            log "✅ InRelease file created."
        fi

        if ! gpg --batch --yes --local-user "$GPG_KEY_ID" -abs -o "$DIST_DIR/Release.gpg" "$RELEASE_FILE" 2>&1 | tee -a "$LOG_FILE"; then
            log_error "Failed to create Release.gpg file for $DIST"
        else
            log "✅ Release.gpg file created."
        fi
    done

    log "✅ Metadata generation complete."

    # Fix permissions
    if ! chown -R nginx:nginx "$PACKAGE_DIR" 2>&1 | tee -a "$LOG_FILE"; then
        log_warning "Failed to change ownership of $PACKAGE_DIR"
    fi

    return 0
}

# 🏁 **Start repository setup**
log "🚀 Starting APT repository setup..."

# Fetch latest distribution versions
if ! fetch_distributions; then
    log_warning "Failed to fetch distributions, using fallback"
fi

if ! create_repo_structure; then
    log_error "Failed to create repository structure"
    exit 1
fi

if ! fetch_packages; then
    log_warning "Initial package fetch failed, continuing anyway..."
fi

if ! generate_override; then
    log_error "Failed to generate override file"
    exit 1
fi

if ! generate_metadata; then
    log_error "Failed to generate metadata"
    exit 1
fi

log "✅ Initial repository setup complete."

# 🔄 **Start background sync**
log "🔄 Starting background sync loop..."
(
    while true; do
        log "⏳ Waiting $SYNC_INTERVAL seconds before next sync..."
        sleep "$SYNC_INTERVAL"

        log "🔄 Starting sync..."
        if fetch_packages; then
            if generate_override && generate_metadata; then
                log "✅ Sync completed successfully."
            else
                log_error "Sync failed during metadata generation."
            fi
        else
            log_warning "Sync failed during package fetch, will retry in $SYNC_INTERVAL seconds."
        fi
    done
) &

SYNC_PID=$!
log "Background sync started with PID $SYNC_PID"

# 🚀 **Start Nginx**
log "🚀 Starting Nginx..."
exec "$@"
