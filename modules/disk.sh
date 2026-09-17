#!/usr/bin/env bash

set -euo pipefail
IFS=$'\n\t'

# 权限检测
if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
    printf '{"error":"root required (use sudo)"}\n' >&2
    exit 5
fi

_trim() {
    local str="${1-}"
    str="${str#"${str%%[![:space:]]*}"}"
    str="${str%"${str##*[![:space:]]}"}"
    printf '%s' "$str"
}

_normalize() {
    local val
    val="$(_trim "${1-}")"
    case "$val" in
        '' | Unknown | unknown | None | 'N/A' | NA | No | none) printf '' ;;
        *) printf '%s' "$val" ;;
    esac
}

_json_escape() {
    local str="${1-}"
    str="${str//\\/\\\\}"
    str="${str//\"/\\\"}"
    printf '%s' "$str"
}

collect() {
    command -v lsblk > /dev/null 2>&1 || {
        printf '{"error":"lsblk not found"}\n' >&2
        exit 1
    }

    command -v jq > /dev/null 2>&1 || {
        printf '{"error":"jq not found"}\n' >&2
        exit 1
    }

    local lsblk_json disks_json
    lsblk_json="$(lsblk -d -b -J -o NAME,VENDOR,MODEL,SIZE,ROTA,TRAN,SERIAL,TYPE 2> /dev/null || true)"

    [[ -n "$lsblk_json" ]] || {
        printf '{"error":"lsblk failed"}\n' >&2
        exit 1
    }

    disks_json="$(jq -c '
        # 字节数 → 厂商标称容量 (十进制: 1TB=10^12, 1GB=10^9)
        def fmt_size:
            if . >= 1000000000000 then
                (((. / 1000000000000 * 10) | round) / 10 | tostring | if endswith(".0") then .[0:-2] else . end) + "TB"
            elif . >= 1000000000 then
                (((. / 1000000000 * 10) | round) / 10) as $g
                | if $g >= 1000 then
                      (($g / 1000 * 10 | round) / 10 | tostring | if endswith(".0") then .[0:-2] else . end) + "TB"
                  else
                      ($g | tostring | if endswith(".0") then .[0:-2] else . end) + "GB"
                  end
            elif . >= 1000000 then
                (((. / 1000000 * 10) | round) / 10 | tostring | if endswith(".0") then .[0:-2] else . end) + "MB"
            else
                (. | tostring) + "B"
            end;
        [.blockdevices[]? | select(.type == "disk")] as $disks
        | [
            $disks[] | {
                name,
                vendor: ((.vendor // "") | gsub("^\\s+|\\s+$"; "")),
                model: ((.model // "") | gsub("^\\s+|\\s+$"; "")),
                size: ((.size // 0) | fmt_size),
                type: (if .tran == "nvme" then "NVMe SSD"
                       elif (.rota == true or .rota == 1) then "HDD"
                       elif (.rota == false or .rota == 0) then "SSD"
                       else "Unknown" end),
                serial: ((.serial // "") | gsub("^\\s+|\\s+$"; ""))
            }
        ] | sort_by(.name)' <<< "$lsblk_json")"

    jq -c --argjson disks "$disks_json" '{disks: $disks}' <<< '{}'
}

collect
