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

# 📊 **Generate health check status**
generate_health_status() {
    HEALTH_FILE="$PACKAGE_DIR/health.json"
    STATUS_FILE="$PACKAGE_DIR/status.html"

    # Count packages
    PKG_COUNT=$(find "$PACKAGE_DIR/pool/main" -maxdepth 1 -type f -name "*.deb" 2>/dev/null | wc -l)
    TOTAL_SIZE=$(du -sh "$PACKAGE_DIR/pool/main" 2>/dev/null | cut -f1 || echo "0")
    LAST_SYNC=$(date -Ru)
    UPTIME=$(awk '{print int($1)}' /proc/uptime 2>/dev/null || echo "0")

    # Generate JSON health check
    cat > "$HEALTH_FILE" <<EOF
{
  "status": "healthy",
  "timestamp": "$(date -Iseconds)",
  "uptime_seconds": $UPTIME,
  "distributions": "$(echo $DISTRIBUTIONS | tr ' ' ',')",
  "architectures": "$(echo $ARCHITECTURES | tr ' ' ',')",
  "packages": {
    "count": $PKG_COUNT,
    "total_size": "$TOTAL_SIZE"
  },
  "last_sync": "$LAST_SYNC",
  "version": "2.0.0"
}
EOF

    log "✅ Health status updated: $PKG_COUNT packages, $TOTAL_SIZE"
}

# 🌐 **Generate welcome page**
generate_welcome_page() {
    INDEX_FILE="$PACKAGE_DIR/index.html"

    # Get server hostname
    HOSTNAME=$(hostname 2>/dev/null || echo "apt-server")

    cat > "$INDEX_FILE" <<'HTMLEOF'
<!DOCTYPE html>
<html lang="en">
<head>
    <meta charset="UTF-8">
    <meta name="viewport" content="width=device-width, initial-scale=1.0">
    <title>Gochu APT Repository</title>
    <style>
        * { margin: 0; padding: 0; box-sizing: border-box; }
        body { font-family: 'Segoe UI', Tahoma, Geneva, Verdana, sans-serif; background: linear-gradient(135deg, #667eea 0%, #764ba2 100%); min-height: 100vh; padding: 20px; }
        .container { max-width: 900px; margin: 0 auto; background: white; border-radius: 12px; box-shadow: 0 20px 60px rgba(0,0,0,0.3); overflow: hidden; }
        .header { background: linear-gradient(135deg, #667eea 0%, #764ba2 100%); color: white; padding: 40px; text-align: center; }
        .header h1 { font-size: 2.5em; margin-bottom: 10px; }
        .header p { font-size: 1.1em; opacity: 0.9; }
        .content { padding: 40px; }
        .section { margin-bottom: 30px; }
        .section h2 { color: #667eea; margin-bottom: 15px; font-size: 1.8em; border-bottom: 2px solid #667eea; padding-bottom: 10px; }
        .code-block { background: #f4f4f4; border-left: 4px solid #667eea; padding: 15px; border-radius: 4px; overflow-x: auto; font-family: 'Courier New', monospace; margin: 10px 0; }
        .code-block code { color: #333; }
        .info-grid { display: grid; grid-template-columns: repeat(auto-fit, minmax(200px, 1fr)); gap: 15px; margin: 20px 0; }
        .info-card { background: #f8f9fa; padding: 20px; border-radius: 8px; text-align: center; border: 2px solid #e9ecef; }
        .info-card .label { font-size: 0.9em; color: #666; margin-bottom: 5px; }
        .info-card .value { font-size: 1.5em; font-weight: bold; color: #667eea; }
        .badge { display: inline-block; padding: 5px 12px; background: #667eea; color: white; border-radius: 20px; font-size: 0.9em; margin: 5px; }
        .footer { background: #f8f9fa; padding: 20px; text-align: center; color: #666; font-size: 0.9em; }
        .btn { display: inline-block; padding: 12px 24px; background: #667eea; color: white; text-decoration: none; border-radius: 6px; margin: 10px 5px; transition: all 0.3s; }
        .btn:hover { background: #764ba2; transform: translateY(-2px); box-shadow: 0 4px 12px rgba(0,0,0,0.2); }
        .warning { background: #fff3cd; border-left: 4px solid #ffc107; padding: 15px; border-radius: 4px; margin: 10px 0; }
    </style>
</head>
<body>
    <div class="container">
        <div class="header">
            <h1>🚀 Gochu APT Repository</h1>
            <p>Your Custom Debian/Ubuntu Package Server</p>
        </div>

        <div class="content">
            <div class="section">
                <h2>📦 Repository Information</h2>
                <div class="info-grid" id="stats">
                    <div class="info-card">
                        <div class="label">Packages</div>
                        <div class="value" id="pkg-count">Loading...</div>
                    </div>
                    <div class="info-card">
                        <div class="label">Total Size</div>
                        <div class="value" id="total-size">Loading...</div>
                    </div>
                    <div class="info-card">
                        <div class="label">Distributions</div>
                        <div class="value" id="dist-count">Loading...</div>
                    </div>
                    <div class="info-card">
                        <div class="label">Status</div>
                        <div class="value" id="status">✅ Healthy</div>
                    </div>
                </div>
            </div>

            <div class="section">
                <h2>🐧 Supported Distributions</h2>
                <div id="distributions">Loading...</div>
            </div>

            <div class="section">
                <h2>🔧 Quick Setup</h2>
                <p>Add this repository to your system in 3 easy steps:</p>

                <h3 style="margin-top: 20px;">Step 1: Add GPG Key</h3>
                <div class="code-block">
                    <code>curl -fsSL http://YOUR_SERVER/gpg.key | sudo gpg --dearmor -o /etc/apt/keyrings/gochu-apt.gpg</code>
                </div>

                <h3 style="margin-top: 20px;">Step 2: Add Repository</h3>
                <div class="code-block">
                    <code>echo "deb [signed-by=/etc/apt/keyrings/gochu-apt.gpg] http://YOUR_SERVER/packages $(lsb_release -sc) main" | sudo tee /etc/apt/sources.list.d/gochu-apt.list</code>
                </div>

                <h3 style="margin-top: 20px;">Step 3: Update Package List</h3>
                <div class="code-block">
                    <code>sudo apt update</code>
                </div>

                <div class="warning">
                    <strong>⚠️ Note:</strong> Replace <code>YOUR_SERVER</code> with your actual server address.
                </div>
            </div>

            <div class="section">
                <h2>📚 Available Packages</h2>
                <p>Browse available packages:</p>
                <div style="margin: 20px 0;">
                    <a href="/packages/pool/main/" class="btn">📦 Browse Package Pool</a>
                    <a href="/health.json" class="btn">📊 Health Check (JSON)</a>
                </div>
            </div>

            <div class="section">
                <h2>🔍 Manual Repository Configuration</h2>
                <p>For Ubuntu/Debian systems, add the following to your <code>/etc/apt/sources.list</code>:</p>
                <div class="code-block" id="sources-list">
                    <code># Loading...</code>
                </div>
            </div>
        </div>

        <div class="footer">
            <p>Powered by <strong>Gochu APT Server</strong> v2.0.0</p>
            <p>Auto-synced every 5 minutes | Last updated: <span id="last-update">Just now</span></p>
        </div>
    </div>

    <script>
        // Fetch and display health data
        fetch('/health.json')
            .then(res => res.json())
            .then(data => {
                document.getElementById('pkg-count').textContent = data.packages.count;
                document.getElementById('total-size').textContent = data.packages.total_size;

                const dists = data.distributions.split(',');
                document.getElementById('dist-count').textContent = dists.length;

                // Display distributions as badges
                const distHtml = dists.map(d => `<span class="badge">${d}</span>`).join('');
                document.getElementById('distributions').innerHTML = distHtml;

                // Generate sources.list entries
                let sourcesList = '';
                dists.forEach(dist => {
                    sourcesList += `deb [signed-by=/etc/apt/keyrings/gochu-apt.gpg] http://${window.location.host}/packages ${dist} main\n`;
                });
                document.getElementById('sources-list').innerHTML = `<code>${sourcesList}</code>`;

                // Update timestamp
                const updateTime = new Date(data.timestamp);
                document.getElementById('last-update').textContent = updateTime.toLocaleString();
            })
            .catch(err => {
                console.error('Failed to load health data:', err);
                document.getElementById('pkg-count').textContent = 'N/A';
                document.getElementById('total-size').textContent = 'N/A';
                document.getElementById('dist-count').textContent = 'N/A';
                document.getElementById('distributions').innerHTML = '<span class="badge">Ubuntu</span><span class="badge">Debian</span>';
            });
    </script>
</body>
</html>
HTMLEOF

    log "✅ Welcome page generated at $INDEX_FILE"
}

# 🧹 **Cleanup old package versions**
cleanup_old_packages() {
    log "🧹 Starting package cleanup..."

    # Retention policy: keep last N versions of each package
    KEEP_VERSIONS=${KEEP_VERSIONS:-3}

    if [ "$KEEP_VERSIONS" -lt 1 ]; then
        log_warning "KEEP_VERSIONS must be >= 1, skipping cleanup"
        return 0
    fi

    # Find all unique package names
    PACKAGE_NAMES=$(find "$PACKAGE_DIR/pool/main" -maxdepth 1 -type f -name "*.deb" -exec dpkg-deb --show --showformat='${Package}\n' {} \; 2>/dev/null | sort -u)

    REMOVED_COUNT=0
    FREED_SPACE=0

    for PKG_NAME in $PACKAGE_NAMES; do
        # Find all versions of this package, sorted by modification time (newest first)
        PKG_FILES=$(find "$PACKAGE_DIR/pool/main" -maxdepth 1 -type f -name "*.deb" -exec sh -c '
            if dpkg-deb --show --showformat="${Package}\n" "$1" 2>/dev/null | grep -q "^'"$PKG_NAME"'$"; then
                echo "$1"
            fi
        ' _ {} \; | xargs -r ls -t 2>/dev/null)

        # Count versions
        VERSION_COUNT=$(echo "$PKG_FILES" | grep -c . || echo "0")

        if [ "$VERSION_COUNT" -gt "$KEEP_VERSIONS" ]; then
            # Remove old versions (keep only the newest KEEP_VERSIONS)
            echo "$PKG_FILES" | tail -n +$((KEEP_VERSIONS + 1)) | while IFS= read -r OLD_FILE; do
                if [ -f "$OLD_FILE" ]; then
                    FILE_SIZE=$(stat -c%s "$OLD_FILE" 2>/dev/null || stat -f%z "$OLD_FILE" 2>/dev/null || echo "0")
                    log "🗑️  Removing old version: $(basename "$OLD_FILE") ($(numfmt --to=iec-i --suffix=B $FILE_SIZE 2>/dev/null || echo "${FILE_SIZE}B"))"
                    rm -f "$OLD_FILE"
                    REMOVED_COUNT=$((REMOVED_COUNT + 1))
                    FREED_SPACE=$((FREED_SPACE + FILE_SIZE))
                fi
            done
        fi
    done

    if [ "$REMOVED_COUNT" -gt 0 ]; then
        FREED_HUMAN=$(numfmt --to=iec-i --suffix=B $FREED_SPACE 2>/dev/null || echo "${FREED_SPACE} bytes")
        log "✅ Cleanup complete: removed $REMOVED_COUNT old packages, freed $FREED_HUMAN"
    else
        log "✅ Cleanup complete: no old packages to remove"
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

# Cleanup old packages
if ! cleanup_old_packages; then
    log_warning "Package cleanup failed"
fi

# Generate health status
if ! generate_health_status; then
    log_warning "Health status generation failed"
fi

# Generate welcome page
if ! generate_welcome_page; then
    log_warning "Welcome page generation failed"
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
                cleanup_old_packages
                generate_health_status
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
