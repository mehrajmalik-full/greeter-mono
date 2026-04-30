#!/bin/bash

# Migrates Maven packages between GitHub repos using curl (no external tools needed).
#
# Flow: Download all artifacts → Delete from source → Upload to target
#
# Usage: ./migrate-maven-packages.sh <source-owner> <source-repo> <target-owner> <target-repo>
#
# Prereqs:
# 1. gh cli (https://cli.github.com) installed
# 2. Set GITHUB_TOKEN env var (or GH_SOURCE_PAT/GH_TARGET_PAT for different source/target tokens)
#    Token scopes needed: read:packages, delete:packages (source), write:packages + repo (target)
#
# Example:
#   export GITHUB_TOKEN=ghp_xxx
#   ./migrate-maven-packages.sh mehrajmalik-full gradle-multi-project-monorepo mehrajmalik-full greeter-mono

set -e

if [ $# -ne "4" ]; then
    echo "Usage: $0 <source-owner> <source-repo> <target-owner> <target-repo>"
    exit 1
fi

GH_SOURCE_PAT="${GH_SOURCE_PAT:-$GITHUB_TOKEN}"
GH_TARGET_PAT="${GH_TARGET_PAT:-$GITHUB_TOKEN}"

if [ -z "$GH_SOURCE_PAT" ]; then
    echo "Error: set GITHUB_TOKEN or GH_SOURCE_PAT env var"
    exit 1
fi

if [ -z "$GH_TARGET_PAT" ]; then
    echo "Error: set GITHUB_TOKEN or GH_TARGET_PAT env var"
    exit 1
fi

SOURCE_OWNER=$1
SOURCE_REPO=$2
TARGET_OWNER=$3
TARGET_REPO=$4

SOURCE_BASE="https://maven.pkg.github.com/${SOURCE_OWNER}/${SOURCE_REPO}"
TARGET_BASE="https://maven.pkg.github.com/${TARGET_OWNER}/${TARGET_REPO}"

# Detect if source is org or user
if GH_TOKEN=$GH_SOURCE_PAT gh api "/orgs/$SOURCE_OWNER" >/dev/null 2>&1; then
    OWNER_TYPE="orgs"
else
    OWNER_TYPE="users"
fi

echo "Source:     $SOURCE_OWNER/$SOURCE_REPO"
echo "Target:     $TARGET_OWNER/$TARGET_REPO"
echo "Owner type: $OWNER_TYPE"
echo ""

# Download dir — persisted in ~/Downloads for backup
BACKUP_DIR="$HOME/Downloads/maven-migration-${SOURCE_REPO}-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$BACKUP_DIR"
TEMP_DIR="$BACKUP_DIR"
echo "Download dir: $BACKUP_DIR"
echo ""

# Artifact types to migrate
EXTENSIONS=(".jar" "-sources.jar" "-javadoc.jar" ".pom" ".module")

# Track results
DOWNLOAD_OK=0
DOWNLOAD_FAIL=0
DELETE_OK=0
DELETE_FAIL=0
UPLOAD_OK=0
UPLOAD_FAIL=0
UPLOAD_SKIP=0

# List all Maven packages for the source owner
packages=$(GH_TOKEN=$GH_SOURCE_PAT gh api --paginate \
    "/$OWNER_TYPE/$SOURCE_OWNER/packages?package_type=maven" \
    -q '.[] | select(.repository.name == "'"$SOURCE_REPO"'") | .name')

if [ -z "$packages" ]; then
    echo "No Maven packages found in $SOURCE_OWNER/$SOURCE_REPO"
    exit 0
fi

while IFS= read -r package_name; do
    package_group=$(echo "$package_name" | rev | cut -d '.' -f 2- | rev)
    package_artifact=$(echo "$package_name" | rev | cut -d '.' -f 1 | rev)
    group_path=$(echo "$package_group" | tr '.' '/')

    echo "=== Package: ${package_group}:${package_artifact} ==="
    echo ""

    # Collect version IDs and names
    version_data=$(GH_TOKEN=$GH_SOURCE_PAT gh api --paginate \
        "/$OWNER_TYPE/$SOURCE_OWNER/packages/maven/$package_name/versions" \
        -q '.[] | "\(.id) \(.name)"' | sort -t ' ' -k2 -V)

    # -------------------------------------------------------
    # STEP 1: Download all artifacts
    # -------------------------------------------------------
    echo "  [Step 1] Downloading from source..."
    echo ""

    while IFS= read -r version_line; do
        version_id=$(echo "$version_line" | cut -d ' ' -f 1)
        version=$(echo "$version_line" | cut -d ' ' -f 2)
        artifact_base="${package_artifact}-${version}"
        artifact_path="${group_path}/${package_artifact}/${version}"

        mkdir -p "$TEMP_DIR/$package_name/$version"

        for ext in "${EXTENSIONS[@]}"; do
            filename="${artifact_base}${ext}"
            local_file="$TEMP_DIR/$package_name/$version/$filename"
            source_url="${SOURCE_BASE}/${artifact_path}/${filename}"

            http_code=$(curl -s -w "%{http_code}" -o "$local_file" \
                -H "Authorization: token $GH_SOURCE_PAT" \
                -L "$source_url")

            if [ "$http_code" == "200" ]; then
                echo "    [$version] $filename — downloaded"
                DOWNLOAD_OK=$((DOWNLOAD_OK + 1))
            else
                rm -f "$local_file"
                if [ "$http_code" == "404" ]; then
                    echo "    [$version] $filename — not found (skip)"
                else
                    echo "    [$version] $filename — download failed (HTTP $http_code)"
                    DOWNLOAD_FAIL=$((DOWNLOAD_FAIL + 1))
                fi
            fi
        done
    done <<< "$version_data"

    # Verify downloads before proceeding
    downloaded_count=$(find "$TEMP_DIR/$package_name" -type f | wc -l | tr -d ' ')
    if [ "$downloaded_count" -eq 0 ]; then
        echo ""
        echo "  No artifacts downloaded. Skipping delete and upload."
        echo ""
        continue
    fi

    echo ""
    echo "  Downloaded $downloaded_count artifacts."
    echo ""

    # -------------------------------------------------------
    # STEP 2: Delete all versions from source
    # -------------------------------------------------------
    echo "  [Step 2] Deleting from source..."
    echo ""

    version_count=$(echo "$version_data" | wc -l | tr -d ' ')

    if [ "$version_count" -eq 1 ]; then
        # Only one version — must delete entire package (GitHub API rejects last-version delete)
        http_code=$(GH_TOKEN=$GH_SOURCE_PAT gh api --method DELETE \
            "/$OWNER_TYPE/$SOURCE_OWNER/packages/maven/$package_name" \
            2>&1) && delete_status=0 || delete_status=1

        version=$(echo "$version_data" | cut -d ' ' -f 2)
        if [ "$delete_status" -eq 0 ]; then
            echo "    [$version] entire package deleted (single version)"
            DELETE_OK=$((DELETE_OK + 1))
        else
            echo "    [$version] package delete failed: $http_code"
            DELETE_FAIL=$((DELETE_FAIL + 1))
        fi
    else
        while IFS= read -r version_line; do
            version_id=$(echo "$version_line" | cut -d ' ' -f 1)
            version=$(echo "$version_line" | cut -d ' ' -f 2)

            http_code=$(GH_TOKEN=$GH_SOURCE_PAT gh api --method DELETE \
                "/$OWNER_TYPE/$SOURCE_OWNER/packages/maven/$package_name/versions/$version_id" \
                2>&1) && delete_status=0 || delete_status=1

            if [ "$delete_status" -eq 0 ]; then
                echo "    [$version] (ID: $version_id) — deleted"
                DELETE_OK=$((DELETE_OK + 1))
            else
                echo "    [$version] (ID: $version_id) — delete failed: $http_code"
                DELETE_FAIL=$((DELETE_FAIL + 1))
            fi
        done <<< "$version_data"
    fi

    if [ "$DELETE_FAIL" -gt 0 ]; then
        echo ""
        echo "  WARNING: Some deletes failed. Upload may get 422 if package namespace is still claimed."
        echo "  Proceeding with upload anyway..."
    fi

    echo ""

    # -------------------------------------------------------
    # STEP 3: Upload all artifacts to target
    # -------------------------------------------------------
    echo "  [Step 3] Uploading to target..."
    echo ""

    while IFS= read -r version_line; do
        version=$(echo "$version_line" | cut -d ' ' -f 2)
        artifact_base="${package_artifact}-${version}"
        artifact_path="${group_path}/${package_artifact}/${version}"

        for local_file in "$TEMP_DIR/$package_name/$version/"*; do
            [ -f "$local_file" ] || continue
            filename=$(basename "$local_file")
            target_url="${TARGET_BASE}/${artifact_path}/${filename}"

            http_code=$(curl -s -w "%{http_code}" -o /dev/null \
                -X PUT \
                -H "Authorization: token $GH_TARGET_PAT" \
                -H "Content-Type: application/octet-stream" \
                --data-binary "@$local_file" \
                "$target_url")

            if [ "$http_code" == "200" ] || [ "$http_code" == "201" ]; then
                echo "    [$version] $filename — uploaded"
                UPLOAD_OK=$((UPLOAD_OK + 1))
            elif [ "$http_code" == "409" ]; then
                echo "    [$version] $filename — already exists (skip)"
                UPLOAD_SKIP=$((UPLOAD_SKIP + 1))
            elif [ "$http_code" == "422" ]; then
                echo "    [$version] $filename — 422: namespace still owned by source. Delete all versions first."
                UPLOAD_FAIL=$((UPLOAD_FAIL + 1))
            else
                echo "    [$version] $filename — upload failed (HTTP $http_code)"
                UPLOAD_FAIL=$((UPLOAD_FAIL + 1))
            fi
        done
    done <<< "$version_data"

    echo ""
done <<< "$packages"

echo "=== Migration Complete ==="
echo ""
echo "  Downloads:  $DOWNLOAD_OK ok, $DOWNLOAD_FAIL failed"
echo "  Deletes:    $DELETE_OK ok, $DELETE_FAIL failed"
echo "  Uploads:    $UPLOAD_OK ok, $UPLOAD_SKIP skipped, $UPLOAD_FAIL failed"
echo ""
echo "Artifacts saved to: $BACKUP_DIR"
echo "Done."
