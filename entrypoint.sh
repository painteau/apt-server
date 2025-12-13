#!/bin/sh
set -e

PACKAGE_DIR="/usr/share/nginx/html/packages"

# Environment variables with default values
GITHUB_REPO_LIST="${GITHUB_REPO_LIST:-painteau/apt-server}"
BASE_REPO="${BASE_REPO:-painteau/portmapper}"
REPOS_FILE="$PACKAGE_DIR/repos.txt"
OVERRIDE_FILE="$PACKAGE_DIR/override"
SYNC_INTERVAL="${SYNC_INTERVAL:-300}"  # Sync every 5 minutes (300 seconds)
UBUNTU_VERSIONS="${UBUNTU_VERSIONS:-bionic focal jammy noble}"
ARCHITECTURES="${ARCHITECTURES:-amd64 arm64}"

# APT Repository metadata
APT_ORIGIN="${APT_ORIGIN:-Gochu APT Server}"
APT_LABEL="${APT_LABEL:-Gochu Repository}"
APT_SUITE="${APT_SUITE:-stable}"
APT_VERSION="${APT_VERSION:-1.0}"
APT_COMPONENTS="${APT_COMPONENTS:-main}"
APT_DESCRIPTION="${APT_DESCRIPTION:-Custom APT repository for Ubuntu}"

# 🔑 **Check GPG Key**
if [ -z "$GPG_PRIVATE_KEY" ] || [ -z "$GPG_KEY_ID" ]; then
    echo "❌ ERROR: GPG_PRIVATE_KEY or GPG_KEY_ID is missing! Exiting..."
    exit 1
fi

# 🔑 **Import GPG Key**
echo "🔑 Importing GPG key..."
echo "$GPG_PRIVATE_KEY" | sed 's/\\n/\n/g' > /root/gpg_key.asc
gpg --batch --import /root/gpg_key.asc
rm -f /root/gpg_key.asc

if ! gpg --list-keys "$GPG_KEY_ID" >/dev/null 2>&1; then
    echo "❌ ERROR: GPG key import failed! Exiting..."
    exit 1
fi

echo "✅ GPG key successfully imported."

# 🏗️ **Create repository structure**
create_repo_structure() {
    echo "📁 Creating repository structure..."
    for DIST in $UBUNTU_VERSIONS; do
        for ARCH in $ARCHITECTURES; do
            mkdir -p "$PACKAGE_DIR/dists/$DIST/main/binary-$ARCH"
        done
    done
    mkdir -p "$PACKAGE_DIR/pool/main"
    echo "✅ Repository structure created successfully."
}

# 🔄 **Fetch latest packages from GitHub**
fetch_packages() {
    echo "📥 Fetching repos.txt from $GITHUB_REPO_LIST..."

    # Initialize repos.txt with BASE_REPO if it doesn't exist
    if [ ! -f "$REPOS_FILE" ] && [ -n "$BASE_REPO" ]; then
        echo "📝 Creating initial repos.txt with base repository: $BASE_REPO"
        echo "$BASE_REPO" > "$REPOS_FILE"
    fi

    # Fetch repos.txt with error handling
    RESPONSE=$(curl -s -w "\n%{http_code}" "https://api.github.com/repos/$GITHUB_REPO_LIST/contents/repos.txt")
    HTTP_CODE=$(echo "$RESPONSE" | tail -n1)
    BODY=$(echo "$RESPONSE" | sed '$d')

    if [ "$HTTP_CODE" != "200" ]; then
        echo "❌ ERROR: GitHub API returned HTTP $HTTP_CODE"
        echo "⚠️ Skipping sync, will retry in $SYNC_INTERVAL seconds..."
        return 1
    fi

    LATEST_REPOS_URL=$(echo "$BODY" | grep "download_url" | cut -d '"' -f 4)

    if [ -n "$LATEST_REPOS_URL" ]; then
        TEMP_REPOS_FILE="$REPOS_FILE.tmp"
        if wget -q -O "$TEMP_REPOS_FILE" "$LATEST_REPOS_URL"; then
            mv "$TEMP_REPOS_FILE" "$REPOS_FILE"
            echo "✅ repos.txt downloaded and updated."
        else
            echo "⚠️ WARNING: Failed to download repos.txt from $LATEST_REPOS_URL, using existing file."
            rm -f "$TEMP_REPOS_FILE"
        fi
    else
        echo "⚠️ WARNING: Failed to parse repos.txt download URL, using existing file."
    fi

    # Process repos from the repos.txt file
    if [ ! -f "$REPOS_FILE" ]; then
        echo "⚠️ WARNING: No repos.txt file found, skipping package fetch."
        return 1
    fi

    while IFS= read -r GITHUB_REPO || [ -n "$GITHUB_REPO" ]; do
        # Skip empty lines and comments
        [ -z "$GITHUB_REPO" ] || [ "${GITHUB_REPO#\#}" != "$GITHUB_REPO" ] && continue

        echo "🔄 Processing repo: '$GITHUB_REPO'..."

        # Fetch releases with error handling
        RELEASES_RESPONSE=$(curl -s -w "\n%{http_code}" "https://api.github.com/repos/$GITHUB_REPO/releases")
        RELEASES_HTTP_CODE=$(echo "$RELEASES_RESPONSE" | tail -n1)
        RELEASES_BODY=$(echo "$RELEASES_RESPONSE" | sed '$d')

        if [ "$RELEASES_HTTP_CODE" != "200" ]; then
            echo "⚠️ WARNING: GitHub API returned HTTP $RELEASES_HTTP_CODE for $GITHUB_REPO"
            continue
        fi

        LATEST_DEB_URLS=$(echo "$RELEASES_BODY" | grep "browser_download_url" | grep ".deb" | cut -d '"' -f 4)

        if [ -n "$LATEST_DEB_URLS" ]; then
            for URL in $LATEST_DEB_URLS; do
                FILE_NAME=$(basename "$URL")

                if [ ! -f "$PACKAGE_DIR/pool/main/$FILE_NAME" ]; then
                    echo "⬇️ Downloading $URL..."
                    if wget --verbose -P "$PACKAGE_DIR/pool/main" "$URL"; then
                        echo "✅ Download complete: $FILE_NAME"
                    else
                        echo "❌ ERROR: Failed to download $FILE_NAME"
                    fi
                else
                    echo "⚠️ File $FILE_NAME already exists, skipping download."
                fi
            done
        else
            echo "⚠️ No .deb files found for $GITHUB_REPO."
        fi
    done < "$REPOS_FILE"

    return 0
}

# 📝 **Generate `override` file**
generate_override() {
    echo "🔄 Regenerating override file..."
    > "$OVERRIDE_FILE"

    find "$PACKAGE_DIR/pool/main" -maxdepth 1 -type f -name "*.deb" | while read DEB_FILE; do
        PACKAGE_NAME=$(dpkg-deb --show --showformat='${Package}\n' "$DEB_FILE")
        SECTION="utils"
        PRIORITY="optional"

        echo "$PACKAGE_NAME $PRIORITY $SECTION" >> "$OVERRIDE_FILE"
        echo "➕ Added override entry: $PACKAGE_NAME $PRIORITY $SECTION"
    done
}

# 📦 **Generate repository metadata**
generate_metadata() {
    echo "📝 Generating repository metadata..."

    for DIST in $UBUNTU_VERSIONS; do
        for ARCH in $ARCHITECTURES; do
            BIN_DIR="$PACKAGE_DIR/dists/$DIST/main/binary-$ARCH"

            mkdir -p "$BIN_DIR"

            echo "📦 Generating Packages.gz for $DIST $ARCH..."
            if [ "$(ls -A "$PACKAGE_DIR/pool/main"/*.deb 2>/dev/null)" ]; then
                dpkg-scanpackages --multiversion "$PACKAGE_DIR/pool/main" "$OVERRIDE_FILE" | gzip -9c > "$BIN_DIR/Packages.gz"
                dpkg-scanpackages --multiversion "$PACKAGE_DIR/pool/main" "$OVERRIDE_FILE" > "$BIN_DIR/Packages"
            else
                echo "⚠️ WARNING: No .deb files found, skipping package index."
                > "$BIN_DIR/Packages.gz"
                > "$BIN_DIR/Packages"
            fi

            echo "📝 Generating Release file for $DIST..."
            RELEASE_FILE="$PACKAGE_DIR/dists/$DIST/Release"

            cat <<EOF > "$RELEASE_FILE"
Origin: $APT_ORIGIN
Label: $APT_LABEL
Suite: $APT_SUITE
Version: $APT_VERSION
Codename: $DIST
Architectures: $ARCHITECTURES
Components: $APT_COMPONENTS
Description: $APT_DESCRIPTION
Date: $(date -Ru)
EOF

            echo "✅ Release file created."

            # 📌 **Generate hashes**
            echo "🔢 Adding hash sums to Release file..."

            {
                echo "MD5Sum:"
                find "$PACKAGE_DIR/dists/$DIST" -type f ! -name "Release" ! -name "InRelease" ! -name "Release.gpg" | while read FILE; do
                    HASH=$(md5sum "$FILE" | awk '{print $1}')
                    SIZE=$(stat -c%s "$FILE" 2>/dev/null || stat -f%z "$FILE" 2>/dev/null)
                    RELPATH=$(echo "$FILE" | sed "s|$PACKAGE_DIR/dists/$DIST/||")
                    echo " $HASH $SIZE $RELPATH"
                done

                echo "SHA1:"
                find "$PACKAGE_DIR/dists/$DIST" -type f ! -name "Release" ! -name "InRelease" ! -name "Release.gpg" | while read FILE; do
                    HASH=$(sha1sum "$FILE" | awk '{print $1}')
                    SIZE=$(stat -c%s "$FILE" 2>/dev/null || stat -f%z "$FILE" 2>/dev/null)
                    RELPATH=$(echo "$FILE" | sed "s|$PACKAGE_DIR/dists/$DIST/||")
                    echo " $HASH $SIZE $RELPATH"
                done

                echo "SHA256:"
                find "$PACKAGE_DIR/dists/$DIST" -type f ! -name "Release" ! -name "InRelease" ! -name "Release.gpg" | while read FILE; do
                    HASH=$(sha256sum "$FILE" | awk '{print $1}')
                    SIZE=$(stat -c%s "$FILE" 2>/dev/null || stat -f%z "$FILE" 2>/dev/null)
                    RELPATH=$(echo "$FILE" | sed "s|$PACKAGE_DIR/dists/$DIST/||")
                    echo " $HASH $SIZE $RELPATH"
                done
            } >> "$RELEASE_FILE"

            echo "✅ Hashes added to Release file."

            # 🔏 **Sign the Release file**
            echo "🔏 Signing Release file..."
            gpg --batch --yes --local-user "$GPG_KEY_ID" --clearsign -o "$PACKAGE_DIR/dists/$DIST/InRelease" "$RELEASE_FILE"
            gpg --batch --yes --local-user "$GPG_KEY_ID" -abs -o "$PACKAGE_DIR/dists/$DIST/Release.gpg" "$RELEASE_FILE"
            echo "✅ Release file signed."
        done
    done

    echo "✅ Metadata generation complete."

    chown -R nginx:nginx "$PACKAGE_DIR"
}

# 🏁 **Start repository setup**
create_repo_structure
fetch_packages
generate_override
generate_metadata

# 🔄 **Start background sync**
while true; do
    echo "⏳ Waiting $SYNC_INTERVAL seconds before next sync..."
    sleep "$SYNC_INTERVAL"
    if fetch_packages; then
        generate_override
        generate_metadata
        echo "✅ Sync completed successfully."
    else
        echo "⚠️ Sync failed, will retry in $SYNC_INTERVAL seconds."
    fi
done &

# 🚀 **Start Nginx**
exec "$@"