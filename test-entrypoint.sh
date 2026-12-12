#!/bin/sh
set -eu

uid=$(id -u)
identity="$uid:$(id -g)"
if [ "$uid" -eq 0 ] || [ "$identity" != "$BUILD_OWNER" ]; then
    printf 'ERROR: build identity %s must match the non-root image identity %s.\n' \
        "$identity" "$BUILD_OWNER" >&2
    exit 1
fi

printf 'Build identity %s\n' "$identity"
for directory in /app/_build "$REBAR_CACHE_DIR"; do
    if ! probe=$(mktemp "$directory/.write-check.XXXXXX"); then
        printf 'ERROR: %s is not writable by %s. Recreate the affected test volume if its ownership is stale.\n' \
            "$directory" "$identity" >&2
        exit 1
    fi
    owner=$(stat -c '%u:%g' "$probe")
    rm "$probe"
    if [ "$owner" != "$identity" ]; then
        printf 'ERROR: files created in %s have owner %s, expected %s.\n' \
            "$directory" "$owner" "$identity" >&2
        exit 1
    fi
    printf 'Build storage %s created a file owned by %s\n' "$directory" "$owner"
done

exec "$@"
