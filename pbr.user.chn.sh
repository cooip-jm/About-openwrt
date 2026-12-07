#!/bin/sh

TARGET_INTERFACE="${TARGET_INTERFACE:-wan}"
TARGET_SET_4="pbr_${TARGET_INTERFACE}_4_dst_ip_user"
TARGET_SET_6="pbr_${TARGET_INTERFACE}_6_dst_ip_user"
TARGET_IPSET_4="pbr_${TARGET_INTERFACE}_4_dst_net_user"
TARGET_IPSET_6="pbr_${TARGET_INTERFACE}_6_dst_net_user"
TARGET_TABLE="${TARGET_TABLE:-inet fw4}"

# 依次尝试：jsDelivr CDN -> raw 源（可将自建 CF Worker / ghproxy 加到最前面）
SOURCE_URLS="
https://fastly.jsdelivr.net/gh/fernvenue/chn-cidr-list@master/ip.txt
https://cdn.jsdelivr.net/gh/fernvenue/chn-cidr-list@master/ip.txt
https://raw.githubusercontent.com/fernvenue/chn-cidr-list/master/ip.txt
"

# 数量底线校验（防止拉到空文件或 CDN 报错页面）
MIN_V4=1000
MIN_V6=100
WORK_DIR="/tmp/pbr-chn.$$"

log() {
    printf 'pbr-chn: %s\n' "$*" >&2
}

fetch_url() {
    if command -v uclient-fetch >/dev/null 2>&1; then
        uclient-fetch -T 15 -qO- "$1" 2>/dev/null
    elif command -v curl >/dev/null 2>&1; then
        curl -fsSL --max-time 15 "$1" 2>/dev/null
    elif command -v wget >/dev/null 2>&1; then
        wget -T 15 -qO- "$1" 2>/dev/null
    else
        log "uclient-fetch, curl, or wget is required"
        return 1
    fi
}

load_set() {
    file="$1"
    ipset_name="$2"
    nft_set="$3"

    if command -v ipset >/dev/null 2>&1 && ipset -q list "$ipset_name" >/dev/null 2>&1; then
        {
            printf 'flush %s\n' "$ipset_name"
            awk -v s="$ipset_name" '{ print "add " s " " $1 }' "$file"
        } | ipset restore -!
        return $?
    fi

    nft_cmd="${nft:-$(command -v nft)}"
    if [ -n "$nft_cmd" ] && [ -x "$nft_cmd" ] &&
        "$nft_cmd" list set "$TARGET_TABLE" "$nft_set" >/dev/null 2>&1; then
        nft_file="$WORK_DIR/${nft_set}.nft"
        {
            printf 'flush set %s %s\n' "$TARGET_TABLE" "$nft_set"
            printf 'add element %s %s {\n' "$TARGET_TABLE" "$nft_set"
            awk 'NR > 1 { print "," } { printf "  %s", $0 } END { print "" }' "$file"
            printf '}\n'
        } > "$nft_file"

        "$nft_cmd" -f "$nft_file"
        return $?
    fi

    log "target set $nft_set / $ipset_name not found"
    return 1
}

_ret=1
if mkdir -p "$WORK_DIR"; then
    raw="$WORK_DIR/ip.txt"
    v4="$WORK_DIR/v4.txt"
    v6="$WORK_DIR/v6.txt"

    for url in $SOURCE_URLS; do
        if fetch_url "$url" | tr -d '\r' > "$raw"; then
            grep -E '^[0-9]{1,3}(\.[0-9]{1,3}){3}/([0-9]|[12][0-9]|3[0-2])$' "$raw" > "$v4"
            grep -E '^[0-9a-fA-F:]+/([1-9]|[1-9][0-9]|1[01][0-9]|12[0-8])$' "$raw" > "$v6"

            c4=$(wc -l < "$v4" | tr -d ' ')
            c6=$(wc -l < "$v6" | tr -d ' ')

            if [ "$c4" -ge "$MIN_V4" ] && [ "$c6" -ge "$MIN_V6" ]; then
                if load_set "$v4" "$TARGET_IPSET_4" "$TARGET_SET_4" && \
                   load_set "$v6" "$TARGET_IPSET_6" "$TARGET_SET_6"; then
                    _ret=0
                    log "loaded $c4 IPv4 and $c6 IPv6 prefixes from $url"
                    break
                fi
            else
                log "incomplete list from $url (v4=$c4, v6=$c6)"
            fi
        else
            log "fetch failed: $url"
        fi
    done

    rm -rf "$WORK_DIR"
fi

return "$_ret" 2>/dev/null || exit "$_ret"
